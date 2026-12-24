//
//  LoftDesign.swift
//  modlr3d
//
//  What the Loft tool asks for: the ordered sections (sketch profiles or
//  planar body faces), whether the loft closes on itself, and how each end
//  leaves its section. It is stored on the loft feature; older lofts have
//  none and keep their original build.
//
//  `LoftLayout` turns resolved sections into one B-spline surface per
//  matched column. The preview mesh (`ApproximateLoft`) samples those
//  surfaces and the exact solid (`LoftSolidKit`) is built from the very same
//  poles, so they agree.
//

import Foundation
import simd

// MARK: - Design

nonisolated enum LoftContinuity: String, Codable, Hashable, Sendable, CaseIterable {
    /// The walls just start at the section.
    case positional
    /// The walls leave along the section's plane (a sketch), or carry on the
    /// body's walls (a face).
    case tangent
    /// The walls leave square to the section.
    case normal

    var title: String {
        switch self {
        case .positional: return L("G0 – Positional")
        case .tangent: return L("G1 – Tangent")
        case .normal: return L("Normal to Profile")
        }
    }

    var badge: String {
        switch self {
        case .positional: return L("G0")
        case .tangent: return L("G1")
        case .normal: return L("Normal")
        }
    }
}

nonisolated struct LoftEnd: Codable, Hashable, Sendable {
    var continuity: LoftContinuity = .positional
    /// How strongly the end condition pulls; no effect at G0.
    var magnitude = Expr(value: 1)
}

nonisolated enum LoftSectionRef: Codable, Hashable, Sendable {
    case profile(ProfileRef)
    case face(FaceRef)

    var profileRef: ProfileRef? {
        if case let .profile(ref) = self { return ref }
        return nil
    }

    var faceRef: FaceRef? {
        if case let .face(ref) = self { return ref }
        return nil
    }
}

nonisolated struct LoftDesign: Codable, Hashable, Sendable {
    var sections: [LoftSectionRef]
    /// Closes from the last section back to the first: no caps.
    var periodic = false
    var start = LoftEnd()
    var end = LoftEnd()

    static let minMagnitude = 0.1
    static let maxMagnitude = 10.0

    /// The sketch profiles among the sections, in order — what the feature's
    /// `sections` list carries beside the design.
    var profileRefs: [ProfileRef] { sections.compactMap(\.profileRef) }

    func mapped(profile: (ProfileRef) -> ProfileRef, face: (FaceRef) -> FaceRef) -> LoftDesign {
        var out = self
        out.sections = sections.map {
            switch $0 {
            case let .profile(ref): return .profile(profile(ref))
            case let .face(ref): return .face(face(ref))
            }
        }
        return out
    }
}

nonisolated extension FeatureKind {
    /// The one way to make a designed loft: `sections` is derived from the
    /// design so the two can never disagree.
    static func designedLoft(_ design: LoftDesign, boolean: BooleanIntent) -> FeatureKind {
        .loft(sections: design.profileRefs, boolean: boolean, design: design)
    }
}

// MARK: - Resolved input

/// One section as the layout reads it.
nonisolated struct LoftSectionInput: Sendable {
    var profile: Profile
    var holes: [Profile]
    var plane: SketchPlane
    /// A body face only: the walls next to its rim, for a tangent end.
    var walls: LoftRimWalls? = nil
    /// A body face only: per loop (outer, then holes), per wire edge, the
    /// edge's exact curve as homogeneous Bézier spans (x·w, y·w, w) in
    /// `plane`. Nil for an edge the profile already holds exactly (a line,
    /// an arc, a circle).
    var curves: [[[[SIMD3<Double>]]?]] = []

    func curves(ofLoop index: Int) -> [[[SIMD3<Double>]]?] { index < curves.count ? curves[index] : [] }
}

/// The body walls around a face's rim.
nonisolated struct LoftRimWalls: Sendable {
    struct Sample: Sendable {
        var point: SIMD3<Double>
        /// Along the rim, either way round.
        var tangent: SIMD3<Double>
        /// The neighbouring wall's normal there (either sign); zero when the
        /// rim has no neighbour.
        var normal: SIMD3<Double>
    }

    /// Per loop (outer, then holes in the profile's order), per boundary
    /// piece of that loop's profile (its wire edge order), samples along it.
    var loops: [[[Sample]]]
}

// MARK: - Layout

nonisolated struct LoftLayout: Sendable {

    enum Problem: Error, Equatable, Sendable {
        case tooFewSections
        case periodicNeedsThree
        case coplanar
        case sameSections
        case badMagnitude
        case holeCountsDiffer
        case emptySection
        case tangentNeedsOffset
        case noWallToFollow
        case badShape
        case crossesItself

        var message: String {
            switch self {
            case .tooFewSections: return L("Pick at least two sections.")
            case .periodicNeedsThree: return L("A closed loft needs at least three sections.")
            case .coplanar: return L("The sections all lie in one plane. Move one of them off it.")
            case .sameSections: return L("Two neighbouring sections are in the same place.")
            case .badMagnitude: return L("The magnitude must be between 0.1 and 10.")
            case .holeCountsDiffer: return L("Every section needs the same number of holes.")
            case .emptySection: return L("One of the sections has no area.")
            case .tangentNeedsOffset:
                return L("The next section sits straight over this one, so there is no direction to follow. Use Normal to Profile instead.")
            case .noWallToFollow:
                return L("There is no wall next to this face to carry on. Use Normal to Profile instead.")
            case .badShape: return L("These sections can't be joined into a solid.")
            case .crossesItself: return L("The loft would run into itself. Check the order of the sections.")
            }
        }
    }

    /// One wall surface: rational, Bézier spans in u (`uBreaks`, normalized),
    /// a spline in v over `vKnots`. `poles[j][i]` are homogeneous (x·w, y·w,
    /// z·w, w): j along v, i along u.
    struct Surface: Sendable {
        var uDegree: Int
        var uBreaks: [Double]
        var vDegree: Int
        var vKnots: [Double]
        var poles: [[SIMD4<Double>]]
        /// Per section, the section's own poles of this column.
        var sectionPoles: [[SIMD4<Double>]]
        /// Which loop of the first section's profile and which wire edge
        /// (0-based) this wall comes from.
        var sourceLoop: Int
        var sourcePiece: Int
    }

    /// A loop family: the outer loops of all sections, or one hole's.
    struct Family: Sendable {
        var columns: [Surface]
        /// Per column: whether the surface turns smoothly into the next
        /// column there (no crease).
        var smoothAfter: [Bool]
    }

    var design: LoftDesign
    var families: [Family]
    /// The v parameter of each section (and, closed, of the first again).
    var sectionV: [Double]
    /// Per section, the plane normal pointing the way the loft travels.
    var travelNormals: [SIMD3<Double>]
    var planes: [SketchPlane]
    var isPeriodic: Bool { design.periodic }
    var vRange: ClosedRange<Double> { sectionV[0]...sectionV[sectionV.count - 1] }
    /// Overall size, for tolerances.
    var size: Double

    // MARK: Make

    /// The part of a layout that only depends on the sections and on
    /// whether the loft is closed (that changes the travel directions): the
    /// seam matching, which is most of the work. Keep it across a magnitude
    /// or continuity change.
    struct Matched: Sendable {
        var periodic: Bool
        var sectionCount: Int
        var travel: [SIMD3<Double>]
        /// The travel at the first and last section pointing along the
        /// path there, for their end conditions.
        var endTravel: (start: SIMD3<Double>, end: SIMD3<Double>)
        var planes: [SketchPlane]
        var walls: [LoftRimWalls?]
        var size: Double
        var sectionV: [Double]
        /// Per family: the matched columns per section, their compatible
        /// form, and whether each column turns smoothly into the next.
        var columns: [[[LoftLoop.Column]]]
        var compatible: [[LoftLoop.CompatibleColumn]]
        var smoothAfter: [[Bool]]
    }

    static func make(design: LoftDesign, sections: [LoftSectionInput]) -> Result<LoftLayout, Problem> {
        if let problem = checkDesign(design, sectionCount: sections.count) { return .failure(problem) }
        switch match(sections: sections, periodic: design.periodic) {
        case let .failure(problem): return .failure(problem)
        case let .success(matched): return make(design: design, matched: matched)
        }
    }

    private static func checkDesign(_ design: LoftDesign, sectionCount count: Int) -> Problem? {
        guard count >= 2 else { return .tooFewSections }
        if design.periodic, count < 3 { return .periodicNeedsThree }
        for end in [design.start, design.end] where end.continuity != .positional {
            let m = end.magnitude.value
            guard m.isFinite, m >= LoftDesign.minMagnitude - 1e-12, m <= LoftDesign.maxMagnitude + 1e-12 else {
                return .badMagnitude
            }
        }
        return nil
    }

    static func match(sections: [LoftSectionInput], periodic: Bool) -> Result<Matched, Problem> {
        let count = sections.count
        guard count >= 2 else { return .failure(.tooFewSections) }
        if periodic, count < 3 { return .failure(.periodicNeedsThree) }
        let holeCount = sections[0].holes.count
        guard sections.allSatisfy({ $0.holes.count == holeCount }) else { return .failure(.holeCountsDiffer) }

        // Section loops in world space.
        var outers: [LoftLoop] = []
        for section in sections {
            guard let loop = LoftLoop(section.profile, curves: section.curves(ofLoop: 0),
                                      plane: section.plane, loopIndex: 0) else {
                return .failure(.emptySection)
            }
            outers.append(loop)
        }
        let size = outers.map(\.radius).max() ?? 1
        let centres = outers.map(\.centre)
        // All in one plane: every centre and every plane on the first plane.
        let n0 = simd_normalize(sections[0].plane.normal)
        if sections.allSatisfy({ abs(simd_dot(simd_normalize($0.plane.normal), n0)) > 1 - 1e-9 })
            && centres.allSatisfy({ abs(simd_dot($0 - sections[0].plane.origin, n0)) < 1e-7 * max(1, size) }) {
            return .failure(.coplanar)
        }

        // Which way the loft travels through each section.
        var travel: [SIMD3<Double>] = periodic ? periodicTravel(sections: sections, centres: centres) : []
        for s in 0..<count where !periodic {
            let ahead: SIMD3<Double>
            if s == 0 {
                ahead = centres[1] - centres[0]
            } else if s == count - 1 {
                ahead = centres[s] - centres[s - 1]
            } else {
                ahead = centres[s + 1] - centres[s - 1]
            }
            let n = simd_normalize(sections[s].plane.normal)
            let along = simd_dot(n, ahead)
            if abs(along) > 0.05 * simd_length(ahead) {
                travel.append(along >= 0 ? n : -n)
            } else if let previous = travel.last {
                travel.append(simd_dot(n, previous) >= 0 ? n : -n)
            } else {
                // Sideways first section: take the next one's way round.
                let next = simd_normalize(sections[1].plane.normal)
                let a = simd_dot(next, ahead)
                let way = abs(a) > 1e-12 ? (a >= 0 ? next : -next) : n
                travel.append(simd_dot(n, way) >= 0 ? n : -n)
            }
        }
        // The end conditions leave along the path, which on a closed loft
        // need not be the way its loops wind: a stack runs up its sections
        // and back down, so it crosses the first and last ones going down.
        var endTravel = (start: travel[0], end: travel[count - 1])
        if periodic {
            func along(_ s: Int) -> SIMD3<Double> {
                let t = travel[s]
                var way = centres[(s + 1) % count] - centres[(s + count - 1) % count]
                if abs(simd_dot(t, way)) < 0.05 * simd_length(way) {
                    way = s == 0 ? centres[1] - centres[0] : centres[s] - centres[s - 1]
                }
                return simd_dot(t, way) < 0 ? -t : t
            }
            endTravel = (along(0), along(count - 1))
        }
        for s in 0..<count { outers[s].orient(along: travel[s]) }

        // Holes, matched by their centre relative to the outer.
        var holeFamilies: [[LoftLoop]] = []
        if holeCount > 0 {
            var perSection: [[LoftLoop]] = []
            for (s, section) in sections.enumerated() {
                var loops: [LoftLoop] = []
                for (h, hole) in section.holes.enumerated() {
                    guard var loop = LoftLoop(hole, curves: section.curves(ofLoop: h + 1),
                                              plane: section.plane, loopIndex: h + 1) else {
                        return .failure(.emptySection)
                    }
                    loop.orient(along: travel[s])
                    loops.append(loop)
                }
                perSection.append(loops)
            }
            var order: [[Int]] = [Array(0..<holeCount)]
            for s in 1..<count {
                let turn = LoftLoop.rotation(from: travel[s - 1], to: travel[s])
                let previous = order[s - 1].map { perSection[s - 1][$0].centre - centres[s - 1] }
                let here = perSection[s].map { $0.centre - centres[s] }
                order.append(matched(previous.map { simd_act(turn, $0) }, here))
            }
            holeFamilies = (0..<holeCount).map { h in (0..<count).map { perSection[$0][order[$0][h]] } }
        }

        var columnsPerFamily: [[[LoftLoop.Column]]] = []
        for loops in [outers] + holeFamilies {
            let aligned = align(loops, centres: centres, travel: travel)
            let columns = matchedColumns(aligned)
            guard let first = columns.first?.count, first > 0, columns.allSatisfy({ $0.count == first }) else {
                return .failure(.badShape)
            }
            columnsPerFamily.append(columns)
        }

        // v: averaged chord between matching points, the same for every column.
        var chords: [Double] = []
        let spans = periodic ? count : count - 1
        for k in 0..<spans {
            let a = k, b = (k + 1) % count
            var sum = 0.0, n = 0
            for columns in columnsPerFamily {
                for c in columns[a].indices {
                    for t in [0.0, 0.25, 0.5, 0.75] {
                        sum += simd_distance(columns[a][c].point(t), columns[b][c].point(t))
                        n += 1
                    }
                }
            }
            let chord = sum / Double(max(1, n))
            guard chord > 1e-7 * max(1, size) else { return .failure(.sameSections) }
            chords.append(chord)
        }
        var sectionV = [0.0]
        for chord in chords { sectionV.append(sectionV[sectionV.count - 1] + chord) }

        var compatibles: [[LoftLoop.CompatibleColumn]] = [], smooths: [[Bool]] = []
        for columns in columnsPerFamily {
            let compatible = columns[0].indices.map { c in LoftLoop.Column.compatible(columns.map { $0[c] }) }
            // Smooth into the next column when every section turns smoothly there.
            let smooth = compatible.indices.map { c -> Bool in
                let next = (c + 1) % compatible.count
                return (0..<count).allSatisfy { s in
                    let a = LoftLoop.endTangent(compatible[c].poles[s], atStart: false)
                    let b = LoftLoop.endTangent(compatible[next].poles[s], atStart: true)
                    return simd_dot(a, b) > cos(8 * Double.pi / 180)
                }
            }
            compatibles.append(compatible)
            smooths.append(smooth)
        }
        return .success(Matched(periodic: periodic, sectionCount: count, travel: travel, endTravel: endTravel,
                                planes: sections.map(\.plane), walls: sections.map(\.walls), size: size,
                                sectionV: sectionV, columns: columnsPerFamily, compatible: compatibles,
                                smoothAfter: smooths))
    }

    /// A closed loft's travel per section. Each link to the next section is
    /// read as a circular arc leaving along this section's normal: its
    /// tangent at the far end says whether the next normal runs the same way
    /// or flipped. That keeps a stack (which runs up and back down) wound one
    /// way, and turns a true ring. Flips round the loop must be even; the
    /// least certain one gives way.
    private static func periodicTravel(sections: [LoftSectionInput], centres: [SIMD3<Double>]) -> [SIMD3<Double>] {
        let count = sections.count
        let normals = sections.map { simd_normalize($0.plane.normal) }
        var flips: [Bool] = [], certainty: [Double] = []
        for a in 0..<count {
            let b = (a + 1) % count
            let chord = centres[b] - centres[a]
            let length = simd_length(chord)
            var predicted = normals[a]
            if length > 1e-12 {
                let c = chord / length
                predicted = 2 * simd_dot(normals[a], c) * c - normals[a]
            }
            let d = simd_dot(predicted, normals[b])
            flips.append(d < 0)
            certainty.append(abs(d))
        }
        if flips.filter({ $0 }).count % 2 == 1, let weakest = certainty.indices.min(by: { certainty[$0] < certainty[$1] }) {
            flips[weakest].toggle()
        }
        var travel = normals
        var sign = 1.0
        for s in 1..<count {
            if flips[s - 1] { sign = -sign }
            travel[s] = sign * normals[s]
        }
        let ahead = centres[1] - centres[0]
        var way = simd_dot(travel[0], ahead)
        if abs(way) < 0.05 * simd_length(ahead) { way = simd_dot(travel[0], centres[1] - centres[count - 1]) }
        return way < 0 ? travel.map { -$0 } : travel
    }

    /// The layout from an already matched section list: end derivatives and
    /// the v spline only. `matched` must have been made with the design's
    /// `periodic`.
    static func make(design: LoftDesign, matched m: Matched) -> Result<LoftLayout, Problem> {
        if let problem = checkDesign(design, sectionCount: m.sectionCount) { return .failure(problem) }
        precondition(m.periodic == design.periodic, "matched with a different periodic setting")
        let count = m.sectionCount
        let vSpline = VSpline(sites: m.sectionV, periodic: design.periodic,
                              start: design.start.continuity, end: design.end.continuity)
        var families: [Family] = []
        for (f, columns) in m.columns.enumerated() {
            var surfaces: [Surface] = []
            let compatible = m.compatible[f]
            var startD: [[SIMD4<Double>]]? = nil, endD: [[SIMD4<Double>]]? = nil
            for (isEnd, end) in [(false, design.start), (true, design.end)] where end.continuity != .positional {
                let s = isEnd ? count - 1 : 0
                let neighbour = isEnd ? count - 2 : 1
                let result = endDerivatives(
                    continuity: end.continuity, magnitude: end.magnitude.value, at: s, neighbour: neighbour,
                    family: compatible, travel: isEnd ? m.endTravel.end : m.endTravel.start, walls: m.walls[s],
                    loopIndex: columns[s].first?.loopIndex ?? f, columns: columns[s], size: m.size)
                switch result {
                case let .failure(problem): return .failure(problem)
                case let .success(d): if isEnd { endD = d } else { startD = d }
                }
            }
            for c in compatible.indices {
                let col = compatible[c]
                guard let poles = vSpline.solve(sections: col.poles,
                                                startDerivative: startD?[c], endDerivative: endD?[c]) else {
                    return .failure(.badShape)
                }
                guard poles.allSatisfy({ $0.allSatisfy { $0.w > 1e-9 } }) else { return .failure(.badShape) }
                surfaces.append(Surface(
                    uDegree: col.degree, uBreaks: col.breaks, vDegree: vSpline.degree, vKnots: vSpline.knots,
                    poles: poles, sectionPoles: col.poles,
                    sourceLoop: f == 0 ? 0 : columns[0][c].loopIndex, sourcePiece: columns[0][c].piece))
            }
            families.append(Family(columns: surfaces, smoothAfter: m.smoothAfter[f]))
        }
        return .success(LoftLayout(design: design, families: families, sectionV: m.sectionV,
                                   travelNormals: m.travel, planes: m.planes, size: max(m.size, 1e-6)))
    }

    /// Greedy nearest match of `here` to `previous` (index into `here` for each).
    private static func matched(_ previous: [SIMD3<Double>], _ here: [SIMD3<Double>]) -> [Int] {
        var pairs: [(Double, Int, Int)] = []
        for (i, p) in previous.enumerated() {
            for (j, q) in here.enumerated() { pairs.append((simd_distance_squared(p, q), i, j)) }
        }
        pairs.sort { $0.0 < $1.0 }
        var out = Array(repeating: -1, count: previous.count)
        var used = Set<Int>()
        for (_, i, j) in pairs where out[i] < 0 && !used.contains(j) {
            out[i] = j
            used.insert(j)
        }
        return out
    }

    /// Each loop's seam set against the previous loop's, carried over by the
    /// turn between their planes.
    private static func align(_ loops: [LoftLoop], centres: [SIMD3<Double>],
                              travel: [SIMD3<Double>]) -> [LoftLoop] {
        var out = [loops[0]]
        for s in 1..<loops.count {
            let previous = out[s - 1]
            let turn = LoftLoop.rotation(from: travel[s - 1], to: travel[s])
            let samples = 48
            let reference = (0..<samples).map { k -> SIMD3<Double> in
                simd_act(turn, (previous.point(atFraction: Double(k) / Double(samples)) - previous.centre)
                         / previous.radius)
            }
            out.append(loops[s].seamed(toMatch: reference))
        }
        return out
    }

    /// Split every loop into the same columns: piece for piece when the
    /// counts agree, else at the union of all their corner fractions.
    private static func matchedColumns(_ loops: [LoftLoop]) -> [[LoftLoop.Column]] {
        let counts = Set(loops.map(\.pieces.count))
        if counts.count == 1 {
            return loops.map { loop in loop.pieces.indices.map { loop.column($0) } }
        }
        var fractions: [Double] = []
        for loop in loops { fractions += loop.cornerFractions }
        fractions.sort()
        var cuts: [Double] = []
        for f in fractions where f < 1 - 1e-4 && (cuts.last.map { f - $0 > 1e-4 } ?? true) {
            cuts.append(f)
        }
        return loops.map { $0.columns(cutAt: cuts) }
    }

    // MARK: End derivatives

    /// Per column, per pole: the homogeneous clamped derivative `(w·D, 0)`.
    private static func endDerivatives(
        continuity: LoftContinuity, magnitude: Double, at s: Int, neighbour: Int,
        family: [LoftLoop.CompatibleColumn], travel: SIMD3<Double>, walls: LoftRimWalls?,
        loopIndex: Int, columns: [LoftLoop.Column], size: Double
    ) -> Result<[[SIMD4<Double>]], Problem> {
        func pack(_ pole: SIMD4<Double>, _ d: SIMD3<Double>) -> SIMD4<Double> {
            SIMD4(d.x * pole.w, d.y * pole.w, d.z * pole.w, 0)
        }
        switch continuity {
        case .positional:
            return .success([])
        case .normal:
            let d = travel * magnitude
            return .success(family.map { col in col.poles[s].map { pack($0, d) } })
        case .tangent:
            if let walls {
                return wallDerivatives(magnitude: magnitude, at: s, family: family, travel: travel,
                                       walls: walls, loopIndex: loopIndex, columns: columns)
            }
            var raw: [[SIMD3<Double>]] = []
            var total = 0.0, n = 0
            for col in family {
                raw.append(zip(col.poles[s], col.poles[neighbour]).map { here, there in
                    let a = LoftLoop.project(here), b = LoftLoop.project(there)
                    var d = s == 0 ? b - a : a - b
                    d -= simd_dot(d, travel) * travel
                    total += simd_length(d)
                    n += 1
                    return d
                })
            }
            let mean = total / Double(max(1, n))
            guard mean > 1e-6 * max(1, size) else { return .failure(.tangentNeedsOffset) }
            let scale = magnitude / mean
            return .success(zip(family, raw).map { col, ds in zip(col.poles[s], ds).map { pack($0, $1 * scale) } })
        }
    }

    /// A face's tangent end: each pole leaves along the wall beside it,
    /// scaled to rise 1 along the face normal; a corner takes the body's own
    /// edge there so both columns meeting at it agree.
    private static func wallDerivatives(
        magnitude: Double, at s: Int, family: [LoftLoop.CompatibleColumn], travel: SIMD3<Double>,
        walls: LoftRimWalls, loopIndex: Int, columns: [LoftLoop.Column]
    ) -> Result<[[SIMD4<Double>]], Problem> {
        guard loopIndex < walls.loops.count else { return .failure(.noWallToFollow) }
        let pieces = walls.loops[loopIndex]
        func nearest(_ p: SIMD3<Double>, piece: Int) -> LoftRimWalls.Sample? {
            guard piece < pieces.count else { return nil }
            return pieces[piece].min { simd_distance_squared($0.point, p) < simd_distance_squared($1.point, p) }
        }
        func lift(_ d: SIMD3<Double>) -> SIMD3<Double>? {
            let rise = simd_dot(d, travel)
            guard abs(rise) > 0.05 * simd_length(d) else { return nil }
            return d / rise
        }
        func along(_ p: SIMD3<Double>, piece: Int) -> SIMD3<Double>? {
            guard let sample = nearest(p, piece: piece), simd_length(sample.normal) > 1e-9 else { return nil }
            return lift(simd_cross(sample.normal, sample.tangent))
        }
        func corner(_ p: SIMD3<Double>, before: Int, after: Int) -> SIMD3<Double>? {
            guard before != after, let a = nearest(p, piece: before), let b = nearest(p, piece: after),
                  simd_length(a.normal) > 1e-9, simd_length(b.normal) > 1e-9 else {
                return along(p, piece: after)
            }
            let edge = simd_cross(simd_normalize(a.normal), simd_normalize(b.normal))
            // Walls that meet smoothly: no edge, follow the shared wall.
            guard simd_length(edge) > 0.05 else { return along(p, piece: after) }
            return lift(edge)
        }
        var out: [[SIMD4<Double>]] = []
        for (c, col) in family.enumerated() {
            let piece = columns[c].piece
            let before = columns[(c + columns.count - 1) % columns.count].piece
            let after = columns[(c + 1) % columns.count].piece
            let poles = col.poles[s]
            var ds: [SIMD4<Double>] = []
            for (i, pole) in poles.enumerated() {
                let p = LoftLoop.project(pole)
                let d: SIMD3<Double>?
                if i == 0 { d = corner(p, before: before, after: piece) }
                else if i == poles.count - 1 { d = corner(p, before: piece, after: after) }
                else { d = along(p, piece: piece) }
                guard let d else { return .failure(.noWallToFollow) }
                let v = d * magnitude
                ds.append(SIMD4(v.x * pole.w, v.y * pole.w, v.z * pole.w, 0))
            }
            out.append(ds)
        }
        return .success(out)
    }
}

// MARK: - The v spline

/// The C2 cubic through all sections in v, its poles a linear function of
/// the sections' poles (and the clamped end derivatives).
nonisolated struct VSpline: Sendable {
    var degree: Int
    var knots: [Double]
    /// `inverse[j]` · rows → pole j.
    private var inverse: [[Double]]
    private var rowKinds: [Row]

    private enum Row { case section(Int), startD, endD, zero }

    init(sites: [Double], periodic: Bool, start: LoftContinuity, end: LoftContinuity) {
        let sections = periodic ? sites.count - 1 : sites.count
        let clampStart = start != .positional, clampEnd = end != .positional
        if !periodic, sections == 2, !clampStart, !clampEnd {
            degree = 1
            knots = [sites[0], sites[0], sites[1], sites[1]]
            inverse = [[1, 0], [0, 1]]
            rowKinds = [.section(0), .section(1)]
            return
        }
        degree = 3
        let first = sites[0], last = sites[sites.count - 1]
        var k = [first, first, first, first]
        for i in 1..<(sites.count - 1) {
            k.append(sites[i])
            if periodic, clampEnd, i == sites.count - 2 { k.append(sites[i]) }
        }
        k += [last, last, last, last]
        knots = k
        let m = k.count - 4
        var rows: [[Double]] = [], kinds: [Row] = []
        func basis(_ v: Double, _ derivative: Int) -> [Double] {
            BSplineBasis.values(knots: k, degree: 3, at: v, derivative: derivative, count: m)
        }
        for (i, v) in sites.enumerated() {
            rows.append(basis(v, 0))
            kinds.append(.section(periodic && i == sites.count - 1 ? 0 : i))
        }
        if periodic {
            if clampStart {
                rows.append(basis(first, 1)); kinds.append(.startD)
                rows.append(basis(last, 1)); kinds.append(.startD)
            } else {
                rows.append(zip(basis(first, 1), basis(last, 1)).map { $0 - $1 }); kinds.append(.zero)
                rows.append(zip(basis(first, 2), basis(last, 2)).map { $0 - $1 }); kinds.append(.zero)
            }
            if clampEnd { rows.append(basis(sites[sites.count - 2], 1)); kinds.append(.endD) }
        } else {
            rows.append(basis(first, clampStart ? 1 : 2)); kinds.append(clampStart ? .startD : .zero)
            rows.append(basis(last, clampEnd ? 1 : 2)); kinds.append(clampEnd ? .endD : .zero)
        }
        inverse = VSpline.inverted(rows) ?? []
        rowKinds = kinds
    }

    /// The surface poles `[j][i]` for one column.
    func solve(sections: [[SIMD4<Double>]], startDerivative: [SIMD4<Double>]?,
               endDerivative: [SIMD4<Double>]?) -> [[SIMD4<Double>]]? {
        guard !inverse.isEmpty, let width = sections.first?.count else { return nil }
        let rhs: [[SIMD4<Double>]] = rowKinds.map { kind in
            switch kind {
            case let .section(s): return sections[s]
            case .startD: return startDerivative ?? Array(repeating: .zero, count: width)
            case .endD: return endDerivative ?? Array(repeating: .zero, count: width)
            case .zero: return Array(repeating: .zero, count: width)
            }
        }
        return inverse.map { row in
            (0..<width).map { i in
                var sum = SIMD4<Double>.zero
                for (r, coefficient) in row.enumerated() where coefficient != 0 { sum += coefficient * rhs[r][i] }
                return sum
            }
        }
    }

    private static func inverted(_ a: [[Double]]) -> [[Double]]? {
        let n = a.count
        guard a.allSatisfy({ $0.count == n }) else { return nil }
        var m = a.map { $0 + Array(repeating: 0.0, count: n) }
        for i in 0..<n { m[i][n + i] = 1 }
        for col in 0..<n {
            var pivot = col
            for r in col..<n where abs(m[r][col]) > abs(m[pivot][col]) { pivot = r }
            guard abs(m[pivot][col]) > 1e-12 else { return nil }
            m.swapAt(col, pivot)
            let p = m[col][col]
            for c in 0..<(2 * n) { m[col][c] /= p }
            for r in 0..<n where r != col && m[r][col] != 0 {
                let f = m[r][col]
                for c in 0..<(2 * n) { m[r][c] -= f * m[col][c] }
            }
        }
        return m.map { Array($0[n...]) }
    }
}

/// B-spline basis functions and their derivatives (clamped knot vectors).
nonisolated enum BSplineBasis {
    /// The span index `i` with knots[i] <= v < knots[i+1] (the last span at the end).
    static func span(knots: [Double], degree: Int, at v: Double, count: Int) -> Int {
        if v >= knots[count] { return count - 1 }
        if v <= knots[degree] { return degree }
        var lo = degree, hi = count
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if v < knots[mid] { hi = mid } else { lo = mid }
        }
        return lo
    }

    /// All `count` basis values (or a derivative of them) at `v`.
    static func values(knots: [Double], degree p: Int, at v: Double, derivative: Int, count: Int) -> [Double] {
        var out = Array(repeating: 0.0, count: count)
        let i = span(knots: knots, degree: p, at: v, count: count)
        let ders = derivatives(knots: knots, degree: p, span: i, at: v, upTo: derivative)
        for r in 0...p { out[i - p + r] = ders[derivative][r] }
        return out
    }

    /// The NURBS Book A2.3: nonzero basis derivatives up to `n` at span `i`.
    static func derivatives(knots u: [Double], degree p: Int, span i: Int, at v: Double, upTo n: Int) -> [[Double]] {
        var ndu = Array(repeating: Array(repeating: 0.0, count: p + 1), count: p + 1)
        var left = Array(repeating: 0.0, count: p + 1), right = Array(repeating: 0.0, count: p + 1)
        ndu[0][0] = 1
        if p > 0 {
            for j in 1...p {
                left[j] = v - u[i + 1 - j]
                right[j] = u[i + j] - v
                var saved = 0.0
                for r in 0..<j {
                    ndu[j][r] = right[r + 1] + left[j - r]
                    let temp = ndu[j][r] == 0 ? 0 : ndu[r][j - 1] / ndu[j][r]
                    ndu[r][j] = saved + right[r + 1] * temp
                    saved = left[j - r] * temp
                }
                ndu[j][j] = saved
            }
        }
        var ders = Array(repeating: Array(repeating: 0.0, count: p + 1), count: n + 1)
        for j in 0...p { ders[0][j] = ndu[j][p] }
        guard n > 0 else { return ders }
        var a = Array(repeating: Array(repeating: 0.0, count: p + 1), count: 2)
        for r in 0...p {
            var s1 = 0, s2 = 1
            a[0][0] = 1
            for k in 1...n {
                var d = 0.0
                let rk = r - k, pk = p - k
                if r >= k {
                    a[s2][0] = ndu[pk + 1][rk] == 0 ? 0 : a[s1][0] / ndu[pk + 1][rk]
                    d = a[s2][0] * ndu[rk][pk]
                }
                let j1 = rk >= -1 ? 1 : -rk
                let j2 = (r - 1 <= pk) ? k - 1 : p - r
                if j1 <= j2 {
                    for j in j1...j2 {
                        a[s2][j] = ndu[pk + 1][rk + j] == 0 ? 0 : (a[s1][j] - a[s1][j - 1]) / ndu[pk + 1][rk + j]
                        d += a[s2][j] * ndu[rk + j][pk]
                    }
                }
                if r <= pk {
                    a[s2][k] = ndu[pk + 1][r] == 0 ? 0 : -a[s1][k - 1] / ndu[pk + 1][r]
                    d += a[s2][k] * ndu[r][pk]
                }
                ders[k][r] = d
                swap(&s1, &s2)
            }
        }
        var factor = Double(p)
        if n >= 1 {
            for k in 1...n {
                for j in 0...p { ders[k][j] *= factor }
                factor *= Double(p - k)
            }
        }
        return ders
    }
}
