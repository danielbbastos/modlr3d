import SwiftUI
import simd

/// Which Modify or Transform tool glyph to draw.
enum ModifyToolIconKind: CaseIterable, Hashable {
    case extrude, offsetFace, revolve, sweep, loft
    case chamfer, fillet, shell, replaceFace, deleteFace, imprintEdge
    case union, subtract, intersect
    case patternLinear, patternCircular, patternAlongPath
    case moveRotate, translate, rotate, scale, mirror, split, align

    init(_ boolean: BooleanKind) {
        switch boolean {
        case .union: self = .union
        case .subtract: self = .subtract
        case .intersect: self = .intersect
        }
    }

    init(_ create: CreateTool) {
        switch create {
        case .extrude: self = .extrude
        case .revolve: self = .revolve
        case .sweep: self = .sweep
        case .loft: self = .loft
        }
    }
}

/// A Modify or Transform tool drawn in the look of `ReferenceToolIcon`: gray shaded
/// solids, with what the tool picks or makes in the ink color.
struct ModifyToolIcon: View {
    let kind: ModifyToolIconKind

    var body: some View { ReferenceSceneView(scene: .scene(for: kind)) }
}

extension ReferenceIconScene {
    static func scene(for kind: ModifyToolIconKind) -> ReferenceIconScene {
        switch kind {
        case .extrude:
            // The whole base rises: its two near edges are dashed.
            modify(16.98, 22, 23.02, [
                .box(min: P(0, 0, 0), max: P(1, 1, 0.8)),
                .line([P(0, 1, 0), P(1, 1, 0), P(1, 0, 0)], width: 1.7, gap: 3.6, dash: [2.6, 2.6]),
                .arrow(P(0.5, 0.5, 0.8), P(0.5, 0.5, 1.62)),
            ])
        case .offsetFace:
            modify(17, 20.16, 22.85, [
                .box(min: P(0, 0, 0), max: P(0.8, 1, 1)),
                .face(upright(x: 0.8, y: 0...1, z: 0...1), .ink),
                .arrow(P(0.94, 0.5, 0.5), P(1.75, 0.5, 0.5)),
            ])
        case .revolve: revolve
        case .sweep: sweep
        case .loft: loft
        case .chamfer:
            edgeCut(size: 0.46, profile: [SIMD2(0.54, 1), SIMD2(1, 0.54)])
        case .fillet:
            edgeCut(size: 0.62, profile: steps(12, from: 0, to: .pi / 2).map { a -> SIMD2<Double> in
                SIMD2(0.38 + 0.62 * sin(a), 0.38 + 0.62 * cos(a))
            })
        case .shell: shell
        case .replaceFace:
            modify(14.92, 22, 25.08, [
                .box(min: P(0, 0, 0), max: P(1, 1, 0.42), reference: .top),
                .arrow(P(0.5, 0.5, 0.42), P(0.5, 0.5, 1.12)),
                .plane(wave(y: -0.06) + wave(y: 1.06).reversed()),
            ])
        case .deleteFace:
            modify(17, 22, 22, [
                .box(min: P(0, 0, 0), max: P(1, 1, 1)),
                .face(upright(x: 1, y: 0...1, z: 0...1), .ink),
                .badge(P(1, 0, 1.02), radius: 6.2),
            ])
        case .imprintEdge: imprintEdge
        case .patternLinear:
            // The original cube and three copies in a 2x2.
            modify(12.87, 22, 19.88, cube(0, 0, side: 0.62, original: true) + cube(0.95, 0, side: 0.62)
                   + cube(0, 0.95, side: 0.62) + cube(0.95, 0.95, side: 0.62))
        case .patternCircular: patternCircular
        case .patternAlongPath: patternAlongPath
        case .union:
            coins([.wall(Coins.union, 0...Coins.height), .face(Coins.level(Coins.union), .ink)])
        case .subtract: subtract
        case .intersect:
            coins([.wall(Coins.union, 0...Coins.height), .face(Coins.level(Coins.union), .top),
                   .face(Coins.level(Coins.shared), .ink, gap: 1.6)])
        case .moveRotate:
            // A cube with an arrow along each axis and a turn below.
            modify(16.3, 22, 22.37, [
                .box(min: P(0, 0, 0), max: P(0.72, 0.72, 0.72)),
                .arrow(P(0.36, 0.36, 0.72), P(0.36, 0.36, 1.45)),
                .arrow(P(0.72, 0.36, 0.36), P(1.6, 0.36, 0.36)),
                .arrow(P(0.36, 0.72, 0.36), P(0.36, 1.6, 0.36)),
                .turn(circle(0.6, 0.12, x: 0.74, y: 0.74, from: 12, to: 78)),
            ])
        case .translate: translate
        case .rotate:
            // A block turning about the axis through it.
            modify(15.79, 22, 24.53, [
                .axis(P(0.5, 0.5, -0.3), P(0.5, 0.5, 0)),
                .box(min: P(0, 0, 0.02), max: P(1, 1, 0.72)),
                .axis(P(0.5, 0.5, 0.72), P(0.5, 0.5, 1.8)),
                .turn(circle(0.5, 1.24, from: -40, to: 200)),
            ])
        case .scale: scale
        case .mirror: mirror
        case .split: split
        case .align:
            // A tall and a low block lined up on a shared edge.
            modify(16.36, 22.5, 17.91, [
                .box(min: P(0, -0.1, 0), max: P(0.62, 0.9, 0.8)),
                .box(min: P(0.86, 0.35, 0), max: P(1.48, 0.9, 0.42)),
                .line([P(-0.3, 0.9, 0), P(1.8, 0.9, 0)], width: 2.4, gap: 4.4),
            ])
        }
    }

    /// A scene placed by where the world's origin lands in the glyph.
    private static func modify(_ scale: Double, _ x: Double, _ y: Double, _ parts: [Part]) -> ReferenceIconScene {
        ReferenceIconScene(scale: scale, at: CGPoint(x: x, y: y), center: P(0, 0, 0), parts: parts)
    }

    // MARK: Glyphs

    /// A block moved along an arrow, its old place dashed.
    private static var translate: ReferenceIconScene {
        let top = level(0.8, x: 0...0.8, y: 0...0.8)
        return modify(13.61, 16.52, 17.68, [
            .guide(top + [top[0]]),
            .guide([P(0, 0.8, 0.8), P(0, 0.8, 0), P(0.8, 0.8, 0), P(0.8, 0, 0), P(0.8, 0, 0.8)]),
            .guide([P(0.8, 0.8, 0.8), P(0.8, 0.8, 0)]),
            .box(min: P(1.15, 0, 0), max: P(1.95, 0.8, 0.8)),
            .arrow(P(0.1, 1.12, 0), P(1.75, 1.12, 0)),
        ])
    }

    /// A small cube pushed out to the corners of a dashed larger one.
    private static var scale: ReferenceIconScene {
        modify(17, 22, 22, [
            .guide([P(0, 0, 1), P(1, 0, 1), P(1, 0, 0), P(1, 1, 0), P(0, 1, 0), P(0, 1, 1), P(0, 0, 1)]),
            .box(min: P(0.22, 0.22, 0.22), max: P(0.78, 0.78, 0.78)),
            .arrow(P(0.22, 0.22, 0.78), P(0.03, 0.03, 0.97)),
            .arrow(P(0.78, 0.22, 0.22), P(0.97, 0.03, 0.03)),
            .arrow(P(0.22, 0.78, 0.22), P(0.03, 0.97, 0.03)),
        ])
    }

    /// Two flat triangles facing each other across a dashed line, the copy in ink.
    private static var mirror: ReferenceIconScene {
        let h = 0.3
        func side(_ p: SIMD2<Double>, _ q: SIMD2<Double>) -> [P] {
            [P(p.x, p.y, 0), P(q.x, q.y, 0), P(q.x, q.y, h), P(p.x, p.y, h)]
        }
        func top(_ points: SIMD2<Double>...) -> [P] { points.map { P($0.x, $0.y, h) } }
        let a = SIMD2(-0.2, 0.5), b = SIMD2(0.74, -0.1), c = SIMD2(0.74, 1.1)
        let d = SIMD2(1.26, 1.1), e = SIMD2(1.26, -0.1), f = SIMD2(2.2, 0.5)
        return modify(16.84, 14.71, 11.9, [
            .face(side(c, a), .left),
            .face(side(b, c), .right),
            .face(top(a, b, c), .top),
            .guide([P(1, -0.52, 0.15), P(1, 1.52, 0.15)]),
            .face(side(f, d), .left),
            .face(top(d, e, f), .ink),
        ])
    }

    /// A block cut in two by a slanted plane.
    private static var split: ReferenceIconScene {
        func z(_ x: Double) -> Double { 1.02 - 0.5 * x }
        let cut = [SIMD2(-0.17, -0.17), SIMD2(1.17, -0.17), SIMD2(1.17, 1.17), SIMD2(-0.17, 1.17)]
        return modify(14.88, 22, 25.12, [
            .face([P(0, 1, 0), P(1, 1, 0), P(1, 1, 0.52), P(0, 1, 1.02)], .left),
            .face(upright(x: 1, y: 0...1, z: 0...0.52), .right),
            .plane(cut.map { P($0.x, $0.y, z($0.x)) }),
            .face([P(0, 1, 1.02), P(1, 1, 0.52), P(1, 1, 1.42), P(0, 1, 1.42)], .left),
            .face(upright(x: 1, y: 0...1, z: 0.52...1.42), .right),
            .face(level(1.42, x: 0...1, y: 0...1), .top),
        ])
    }

    /// The original cube at the back and two copies in front, a dashed ring
    /// through all three at half their height.
    private static var patternCircular: ReferenceIconScene {
        let radius = 0.92, side = 0.66
        func at(_ degrees: Double) -> SIMD2<Double> {
            let a = degrees * .pi / 180
            return SIMD2(radius * cos(a), radius * sin(a))
        }
        // Only the stretches of ring outside the cubes are drawn.
        func ring(_ from: Double, _ to: Double) -> Part {
            .line(circle(radius, side / 2, x: 0, y: 0, from: from, to: to), width: 1.3, gap: 2.9, dash: [2.2, 2.4])
        }
        let back = at(225), left = at(105), right = at(345)
        return modify(11.31, 22, 27.57, cube(back.x, back.y, side: side, original: true)
                      + [ring(249.65, 321.9), ring(200.35, 128.15)]
                      + cube(left.x, left.y, side: side) + cube(right.x, right.y, side: side)
                      + [ring(5.75, 84.3)])
    }

    /// The original cube and two copies along a mild S-shaped path that runs
    /// through them at half their height.
    private static var patternAlongPath: ReferenceIconScene {
        let side = 0.72, turn = -40 * Double.pi / 180
        func at(_ t: Double) -> SIMD2<Double> {
            let u = 2.7 * (t - 0.5), w = -0.6 * sin(2 * .pi * t)
            return SIMD2(u * cos(turn) - w * sin(turn), u * sin(turn) + w * cos(turn))
        }
        func path(_ from: Double, _ to: Double) -> Part {
            .line(steps(16, from: from, to: to).map { let p = at($0); return P(p.x, p.y, side / 2) },
                  width: 1.3, gap: 2.9)
        }
        let first = at(0.12), middle = at(0.5), last = at(0.88)
        // The stretch between the first two cubes is hidden behind them.
        return modify(8.18, 20.98, 24.95, cube(first.x, first.y, side: side, original: true)
                      + cube(middle.x, middle.y, side: side) + [path(0.965, 1.17)]
                      + cube(last.x, last.y, side: side)
                      + [path(-0.1, 0.035), path(0.582, 0.756)])
    }

    /// A cube centred on (x, y) standing on the ground, as tall as it is
    /// wide; the `original` one has an ink top.
    private static func cube(_ x: Double, _ y: Double, side: Double, original: Bool = false) -> [Part] {
        let h = side / 2
        let box = Part.box(min: P(x - h, y - h, 0), max: P(x + h, y + h, side))
        return original ? [box, .face(level(side, x: (x - h)...(x + h), y: (y - h)...(y + h)), .ink)] : [box]
    }

    /// A thick ring around its axis, clear of it, with the near quarter open
    /// so the revolved profile shows on both cuts.
    private static var revolve: ReferenceIconScene {
        let outer = 0.86, hole = 0.34, height = 0.74
        func ring(_ radius: Double, _ z: Double, _ from: Double, _ to: Double) -> [P] {
            circle(radius, z, from: from, to: to)
        }
        return modify(16.61, 22, 21.92, [
            .face(ring(hole, 0, 90, 360) + ring(hole, height, 360, 90), .right, gap: 0),
            .face(ring(outer, 0, -45, 0) + ring(outer, height, 0, -45), .right),
            .face(ring(outer, 0, 90, 135) + ring(outer, height, 135, 90), .left),
            .face([P(0.5 + hole, 0.5, 0), P(0.5 + outer, 0.5, 0),
                    P(0.5 + outer, 0.5, height), P(0.5 + hole, 0.5, height)], .ink),
            .face(upright(x: 0.5, y: (0.5 + hole)...(0.5 + outer), z: 0...height), .ink),
            .face(ring(outer, height, 90, 360) + ring(hole, height, 360, 90), .top),
            .axis(P(0.5, 0.5, -0.1), P(0.5, 0.5, 1.42)),
        ])
    }

    /// A pipe lying along an S-shaped path: the path drawn on it, its
    /// profile on the near end.
    private static var sweep: ReferenceIconScene {
        let radius = 0.27, start = 1.05, end = 0.1, bend = 0.42
        let away = steps(10, from: 0, to: .pi / 2).map { a -> P in
            P(bend * sin(a) - 0.1, start - bend * (1 - cos(a)), 0)
        }
        let back = steps(10, from: 0, to: .pi / 2).map { a -> P in
            P(2 * bend - 0.1 - bend * cos(a), end + bend * (1 - sin(a)), 0)
        }
        func cap(x: Double, y: Double) -> [P] {
            steps(36, from: 0, to: 2 * .pi).map { a -> P in P(x, y + radius * cos(a), radius * sin(a)) }
        }
        let path = [P(-0.5, start, 0)] + away + back
        return modify(12.28, 23.86, 16.01, [
            .tube(path + [P(1.3, end, 0)], radius: radius),
            .face(cap(x: -0.5, y: start), .left, gap: 0),
            .line(path, width: 1.9),
            .face(cap(x: 1.3, y: end), .ink),
        ])
    }

    /// A square profile blended up into a round one.
    private static var loft: ReferenceIconScene {
        let low = -0.12, high = 1.12, base = 0.1, top = 1.12, radius = 0.36
        let near = P(high, high, base)
        func arc(_ from: Double, _ to: Double) -> [P] { circle(radius, top, from: from, to: to) }
        return modify(14.03, 22, 19.58, [
            .plane(level(0, x: (low - 0.1)...(high + 0.1), y: (low - 0.1)...(high + 0.1))),
            .face([P(low, high, base), near] + arc(90, 150), .left),
            .face([near, P(high, low, base)] + arc(-60, 0), .right),
            .face([near] + arc(0, 90), .corner),
            .face(arc(0, 360), .ink),
        ])
    }

    /// A block whose top right edge is cut back by `size`. `profile` is the
    /// cut as (x, z), from the top face down to the right one.
    private static func edgeCut(size: Double, profile: [SIMD2<Double>]) -> ReferenceIconScene {
        let near = profile.map { P($0.x, 1, $0.y) }, far = profile.map { P($0.x, 0, $0.y) }
        return modify(17, 22, 22, [
            .face([P(0, 1, 0), P(1, 1, 0)] + near.reversed() + [P(0, 1, 1)], .left),
            .face(upright(x: 1, y: 0...1, z: 0...(1 - size)), .right),
            .face(level(1, x: 0...(1 - size), y: 0...1), .top),
            .face(far + near.reversed(), .ink),
        ])
    }

    /// An open box with its rim in ink. Only the two far inside walls show,
    /// each cut to a triangle by the opening's near edges.
    private static var shell: ReferenceIconScene {
        let height = 0.9, wall = 0.17, inner = 1 - wall
        let back = P(wall, wall, height), front = P(inner, inner, height)
        return modify(17, 22, 21.15, [
            .box(min: P(0, 0, 0), max: P(1, 1, height)),
            .face([back, P(wall, inner, height), front], .right),
            .face([back, P(inner, wall, height), front], .left),
            .rim([level(height, x: 0...1, y: 0...1), level(height, x: wall...inner, y: wall...inner)]),
        ])
    }

    private static func wave(y: Double) -> [P] {
        steps(20, from: 0, to: 1).map { t -> P in
            P(-0.06 + 1.12 * t, y, 1.3 + 0.17 * sin(t * 2 * .pi))
        }
    }

    /// A round profile dropped onto a face, where it leaves a thin edge.
    private static var imprintEdge: ReferenceIconScene {
        let radius = 0.32, face = 0.4, profile = 1.3, side = radius * 0.5.squareRoot()
        func drop(_ x: Double, _ y: Double) -> Part { .guide([P(x, y, face), P(x, y, profile)]) }
        return modify(17, 22, 22.22, [
            .box(min: P(0, 0, 0), max: P(1, 1, face)),
            .line(circle(radius, face), width: 1.1, gap: 2.8),
            drop(0.5 - side, 0.5 + side), drop(0.5 + side, 0.5 - side),
            .plane(circle(radius, profile)),
        ])
    }

    private static var subtract: ReferenceIconScene {
        let side = Coins.radius * 0.5.squareRoot(), cutter = Coins.right
        return coins([
            .wall(Coins.cut, 0...Coins.height),
            .face(Coins.level(Coins.cut), .ink),
            .guide(Coins.level(Coins.cutterOutside)),
            .guide([P(cutter.x + side, cutter.y - side, Coins.height), P(cutter.x + side, cutter.y - side, 0)]),
            .guide(circle(Coins.radius, 0, x: cutter.x, y: cutter.y, from: -45, to: 78)),
        ])
    }

    private static func coins(_ parts: [Part]) -> ReferenceIconScene { modify(14.68, 22, 18.77, parts) }

    /// `count` even steps from one value to another, both included.
    private static func steps(_ count: Int, from: Double, to: Double) -> [Double] {
        let step = (to - from) / Double(count)
        return (0...count).map { from + step * Double($0) }
    }

    /// A level circle, or part of one, counted in degrees from x toward y.
    private static func circle(_ radius: Double, _ z: Double, x: Double = 0.5, y: Double = 0.5,
                               from: Double = 0, to: Double = 360) -> [P] {
        steps(40, from: from * .pi / 180, to: to * .pi / 180).map { a -> P in
            P(x + radius * cos(a), y + radius * sin(a), z)
        }
    }

    /// Two thick coins that overlap side by side: the three booleans share
    /// them. Footprints run counterclockwise with x right and y up.
    private enum Coins {
        static let radius = 0.62, height = 0.56, shift = 0.25
        static let left = SIMD2(0.5 - shift, 0.5 + shift), right = SIMD2(0.5 + shift, 0.5 - shift)
        /// Direction from the left coin to the right one, and the half angle
        /// each coin's rim spends inside the other.
        private static let toRight = -Double.pi / 4
        private static let half = acos(shift * 2.0.squareRoot() / radius)

        private static func arc(_ c: SIMD2<Double>, _ from: Double, _ to: Double) -> [SIMD2<Double>] {
            steps(36, from: from, to: to).map { a -> SIMD2<Double> in
                SIMD2(c.x + radius * cos(a), c.y + radius * sin(a))
            }
        }

        private static let leftOutside = arc(left, toRight + half, toRight + 2 * .pi - half)
        private static let leftInside = arc(left, toRight - half, toRight + half)
        static let cutterOutside = arc(right, toRight + .pi + half, toRight + 3 * .pi - half)
        private static let rightInside = arc(right, toRight + .pi - half, toRight + .pi + half)

        static let union = leftOutside + cutterOutside
        static let cut = leftOutside + rightInside.reversed()
        static let shared = leftInside + rightInside

        static func level(_ footprint: [SIMD2<Double>]) -> [P] { footprint.map { P($0.x, $0.y, height) } }
    }
}
