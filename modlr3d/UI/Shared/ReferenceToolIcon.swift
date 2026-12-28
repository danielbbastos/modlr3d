import SwiftUI
import simd

/// Which Reference tool glyph to draw: the Plane and Axis buttons and every
/// construction each one offers.
enum ReferenceToolIconKind: Hashable {
    case plane, axis
    case planeConstruction(PlaneConstruction)
    case axisConstruction(AxisConstruction)

    static let all: [ReferenceToolIconKind] = [.plane, .axis]
        + PlaneConstruction.allCases.map(Self.planeConstruction)
        + AxisConstruction.allCases.map(Self.axisConstruction)
}

/// A Reference tool drawn as a small solid seen from above a corner: gray
/// shaded blocks, with the plane, axis or picked edge in the ink color.
/// Drawn in the 44×44 space the sketch glyphs use. Gaps between parts are
/// erased, so the button's plain or amber background shows through them.
struct ReferenceToolIcon: View {
    let kind: ReferenceToolIconKind

    var body: some View { ReferenceSceneView(scene: .scene(for: kind)) }
}

/// Draws a scene in the current light or dark tones.
struct ReferenceSceneView: View {
    let scene: ReferenceIconScene
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { ctx, size in
            ReferenceIconPainter(ctx: ctx, size: size, scene: scene, dark: colorScheme == .dark).draw()
        }
    }
}

/// The parts of one glyph in back-to-front order, in a small world with x to
/// the lower right, y to the lower left and z up.
struct ReferenceIconScene {
    typealias P = SIMD3<Double>

    enum Face { case top, left, right }

    /// What a loose face is filled with; `corner` sits between left and right.
    enum Tone { case top, left, right, corner, ink }

    enum Part {
        /// `reference` outlines the face the construction starts from.
        case box(min: P, max: P, reference: Face? = nil)
        /// A standing cylinder on (0.5, 0.5).
        case cylinder(radius: Double, bottom: Double, top: Double)
        /// `second` is the lighter of two planes that cross.
        case plane([P], second: Bool = false)
        /// A gray quad: a surface that is not the plane being made.
        case floor([P])
        case axis(P, P, arrow: Bool = false)
        case edge([P])
        /// A curve, gray so it stands apart from the plane it crosses.
        case curve([P])
        case arrow(P, P)
        /// A curved arrow, its head at the last point.
        case turn([P])
        case arc([P])
        case guide([P])
        case dot(P, radius: Double = 2.8)
        /// A flat face.
        case face([P], Tone, gap: Double = 0.9)
        /// A flat ink face with a hole: its outline, then the hole's.
        case rim([[P]])
        /// The curved side of an upright solid on a counterclockwise footprint.
        case wall([SIMD2<Double>], ClosedRange<Double>)
        /// A round bar along a path, open at both ends.
        case tube([P], radius: Double)
        /// An ink line; `gap` clears a band around it first.
        case line([P], width: Double, gap: Double = 0, dash: [CGFloat] = [])
        /// A four-pointed star, placed in glyph points.
        case spark(CGPoint, radius: Double)
        /// An ink disc with a cross cut out of it, sized in glyph points.
        case badge(P, radius: Double)
    }

    var scale: Double
    /// Where `center` lands in the 44×44 glyph.
    var at = CGPoint(x: 22, y: 22.5)
    var center = P(0.5, 0.5, 0.5)
    var parts: [Part]

    private static let cos30 = 0.866_025_403_784

    private func raw(_ p: P) -> CGPoint {
        CGPoint(x: (p.x - p.y) * Self.cos30 * scale, y: (p.x + p.y) * 0.5 * scale - p.z * scale)
    }

    func project(_ p: P) -> CGPoint {
        let a = raw(p), c = raw(center)
        return CGPoint(x: at.x + a.x - c.x, y: at.y + a.y - c.y)
    }

    // MARK: Glyphs

    static func scene(for kind: ReferenceToolIconKind) -> ReferenceIconScene {
        switch kind {
        case .plane: standingPlane
        case .axis:
            ReferenceIconScene(scale: 15, at: CGPoint(x: 22, y: 23), parts: [
                .axis(P(0.5, 0.5, -0.62), P(0.5, 0.5, 0)),
                .box(min: P(0, 0, 0.08), max: P(1, 1, 0.92)),
                .axis(P(0.5, 0.5, 0.92), P(0.5, 0.5, 1.72), arrow: true),
            ])
        case .planeConstruction(let construction): scene(for: construction)
        case .axisConstruction(let construction): scene(for: construction)
        }
    }

    /// An upright plane standing on a gray floor.
    private static var standingPlane: ReferenceIconScene {
        ReferenceIconScene(scale: 15.5, at: CGPoint(x: 22, y: 24), center: P(0.5, 0.5, 0.4), parts: [
            .floor(level(0, x: -0.12...1.12, y: -0.12...1.12)),
            .plane(upright(x: 0.5, y: -0.12...1.12, z: 0...1.18)),
            // The half in front again, so the plane stands in the floor.
            .floor(level(0, x: 0.5...1.12, y: -0.12...1.12)),
        ])
    }

    private static func scene(for construction: PlaneConstruction) -> ReferenceIconScene {
        switch construction {
        case .offset:
            ReferenceIconScene(scale: 16, at: CGPoint(x: 22, y: 22), center: P(0.5, 0.5, 0.52), parts: [
                .box(min: P(0, 0, 0), max: P(1, 1, 0.34), reference: .top),
                .arrow(P(0.5, 0.5, 0.36), P(0.5, 0.5, 0.98)),
                .plane(level(1.06, x: 0...1, y: 0...1)),
            ])
        case .midplane:
            ReferenceIconScene(scale: 14.5, center: P(0.5, 0.5, 0.4), parts: [
                .box(min: P(0.1, 0.1, -0.3), max: P(0.9, 0.9, 0.36)),
                .plane(level(0.4, x: -0.2...1.2, y: -0.2...1.2)),
                .box(min: P(0.1, 0.1, 0.44), max: P(0.9, 0.9, 1.02)),
            ])
        case .threePoints:
            ReferenceIconScene(scale: 16, parts: [
                .box(min: P(0, 0, 0), max: P(1, 1, 1)),
                .plane([P(1, 0, 1), P(0, 1, 1), P(1, 1, 0)]),
                .dot(P(1, 0, 1), radius: 2.5), .dot(P(0, 1, 1), radius: 2.5), .dot(P(1, 1, 0), radius: 2.5),
            ])
        case .onCurveAtPoint:
            ReferenceIconScene(scale: 14.5, at: CGPoint(x: 22, y: 23), parts: [
                .curve(arch(0...0.5)),
                .plane(upright(x: 0.5, y: -0.12...1.12, z: 0.12...1.4)),
                .curve(arch(0.5...1)),
                .dot(P(0.5, 0.5, 0.86)),
            ])
        case .perpendicularToEdgeAtPoint:
            ReferenceIconScene(scale: 14.2, parts: [
                .box(min: P(-0.35, 0.2, 0.15), max: P(0.5, 0.85, 0.8)),
                .edge([P(-0.35, 0.85, 0.8), P(0.5, 0.85, 0.8)]),
                .plane(upright(x: 0.5, y: -0.2...1.22, z: -0.15...1.2)),
                .box(min: P(0.5, 0.2, 0.15), max: P(1.35, 0.85, 0.8)),
                .edge([P(0.5, 0.85, 0.8), P(1.35, 0.85, 0.8)]),
                .dot(P(0.5, 0.85, 0.8), radius: 2.6),
            ])
        case .throughEdgeAtAngle:
            throughEdge
        case .parallelToFaceAtPoint:
            ReferenceIconScene(scale: 15.5, center: P(0.62, 0.5, 0.5), parts: [
                .box(min: P(-0.2, 0, 0), max: P(0.42, 1, 1), reference: .right),
                .plane(upright(x: 1.22, y: -0.08...1.08, z: -0.08...1.08)),
                .dot(P(1.22, 0.5, 0.5)),
            ])
        }
    }

    /// A plane hinged on a block's back edge, its angle from the block's top.
    private static var throughEdge: ReferenceIconScene {
        let angle = 52 * Double.pi / 180, top = 0.62
        func turned(_ x: Double, _ a: Double, _ radius: Double) -> P {
            P(x, -radius * cos(a), top + radius * sin(a))
        }
        return ReferenceIconScene(scale: 13.6, at: CGPoint(x: 18, y: 29.3), center: P(0.5, 0.5, 0.31), parts: [
            .plane([P(0, 0, top), P(1, 0, top), turned(1, angle, 1), turned(0, angle, 1)]),
            .box(min: P(0, 0, 0), max: P(1, 1, top)),
            .guide([P(1, 0, top), P(1, -1, top)]),
            .arc((0...10).map { turned(1, angle * Double($0) / 10, 0.7) }),
            .edge([P(0, 0, top), P(1, 0, top)]),
        ])
    }

    private static func scene(for construction: AxisConstruction) -> ReferenceIconScene {
        switch construction {
        case .automatic:
            ReferenceIconScene(scale: 13, at: CGPoint(x: 19.5, y: 25.5), parts: [
                .axis(P(0.5, 0.5, -0.62), P(0.5, 0.5, 0)),
                .box(min: P(0, 0, 0.08), max: P(1, 1, 0.92)),
                .axis(P(0.5, 0.5, 0.92), P(0.5, 0.5, 1.75)),
                .spark(CGPoint(x: 34.5, y: 11.5), radius: 6.6),
                .spark(CGPoint(x: 39, y: 21.5), radius: 3.2),
            ])
        case .twoPoints:
            ReferenceIconScene(scale: 15.5, at: CGPoint(x: 22, y: 23), parts: [
                .box(min: P(0, 0, 0), max: P(1, 1, 1)),
                .axis(P(-0.38, 1, -0.38), P(1.62, 1, 1.62)),
                .dot(P(0, 1, 0)), .dot(P(1, 1, 1)),
            ])
        case .twoPlanes:
            // A level and an upright plane, each in two halves so they cross.
            ReferenceIconScene(scale: 14, parts: [
                .plane(upright(x: 0.5, y: -0.12...1.12, z: -0.3...0.5)),
                .plane(level(0.5, x: -0.3...0.5, y: -0.12...1.12), second: true),
                .plane(upright(x: 0.5, y: -0.12...1.12, z: 0.5...1.3)),
                .plane(level(0.5, x: 0.5...1.3, y: -0.12...1.12), second: true),
                .axis(P(0.5, -0.4, 0.5), P(0.5, 1.66, 0.5), arrow: true),
            ])
        case .cylinder:
            ReferenceIconScene(scale: 15.5, at: CGPoint(x: 22, y: 23), parts: [
                .axis(P(0.5, 0.5, -0.6), P(0.5, 0.5, 0)),
                .cylinder(radius: 0.52, bottom: 0.02, top: 0.95),
                .axis(P(0.5, 0.5, 0.95), P(0.5, 0.5, 1.66), arrow: true),
            ])
        case .alongEdge:
            ReferenceIconScene(scale: 15.5, parts: [
                .box(min: P(0, 0, 0), max: P(1, 1, 1)),
                .axis(P(-0.42, 1, 1), P(1.6, 1, 1), arrow: true),
            ])
        case .perpendicularToFaceAtPoint:
            ReferenceIconScene(scale: 16.5, at: CGPoint(x: 22, y: 22), center: P(0.5, 0.5, 0.55), parts: [
                .box(min: P(-0.05, -0.05, 0), max: P(1.05, 1.05, 0.32), reference: .top),
                .guide([P(0.5, 0.98, 0.32), P(0.5, 0.98, 0.78), P(0.5, 0.5, 0.78)]),
                .axis(P(0.5, 0.5, 0.32), P(0.5, 0.5, 1.5), arrow: true),
                .dot(P(0.5, 0.5, 0.32)),
            ])
        }
    }

    // MARK: Shapes

    static func level(_ z: Double, x: ClosedRange<Double>, y: ClosedRange<Double>) -> [P] {
        [P(x.lowerBound, y.lowerBound, z), P(x.upperBound, y.lowerBound, z),
         P(x.upperBound, y.upperBound, z), P(x.lowerBound, y.upperBound, z)]
    }

    static func upright(x: Double, y: ClosedRange<Double>, z: ClosedRange<Double>) -> [P] {
        [P(x, y.lowerBound, z.lowerBound), P(x, y.upperBound, z.lowerBound),
         P(x, y.upperBound, z.upperBound), P(x, y.lowerBound, z.upperBound)]
    }

    /// Part of an arch that runs square through a plane at its top.
    private static func arch(_ range: ClosedRange<Double>) -> [P] {
        (0...16).map { i in
            let t = range.lowerBound + (range.upperBound - range.lowerBound) * Double(i) / 16
            return P(-0.55 + 2.1 * t, 0.5, 0.86 - 3.4 * (t - 0.5) * (t - 0.5))
        }
    }
}

/// Paints a scene into a square of the canvas.
private struct ReferenceIconPainter {
    let ctx: GraphicsContext
    let scene: ReferenceIconScene
    let dark: Bool
    let s: CGFloat
    let offset: CGPoint

    init(ctx: GraphicsContext, size: CGSize, scene: ReferenceIconScene, dark: Bool) {
        self.ctx = ctx
        self.scene = scene
        self.dark = dark
        s = min(size.width, size.height) / 44
        offset = CGPoint(x: (size.width - 44 * s) / 2, y: (size.height - 44 * s) / 2)
    }

    // MARK: Colors

    private var ink: Color { dark ? Self.gray(0xF5F6F8) : Self.gray(0x14171D) }
    private var curveGray: Color { dark ? Self.gray(0xA4AAB6) : Self.gray(0x8B919D) }

    private func color(_ tone: ReferenceIconScene.Tone) -> Color {
        switch tone {
        case .top: self.tone(.top)
        case .left: self.tone(.left)
        case .right: self.tone(.right)
        case .corner: dark ? Self.gray(0x50555E) : Self.gray(0xA4AAB6)
        case .ink: ink
        }
    }

    private func tone(_ face: ReferenceIconScene.Face) -> Color {
        switch face {
        case .top: dark ? Self.gray(0x7B808A) : Self.gray(0xCDD1D9)
        case .left: dark ? Self.gray(0x5C616B) : Self.gray(0xB4B9C4)
        case .right: dark ? Self.gray(0x444851) : Self.gray(0x949AA7)
        }
    }

    private static func gray(_ hex: UInt32) -> Color {
        Color(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
              blue: Double(hex & 0xFF) / 255)
    }

    // MARK: Strokes and fills

    private func place(_ p: CGPoint) -> CGPoint { CGPoint(x: offset.x + p.x * s, y: offset.y + p.y * s) }
    private func at(_ p: SIMD3<Double>) -> CGPoint { place(scene.project(p)) }

    private func path(_ points: [SIMD3<Double>], closed: Bool = false) -> Path {
        var path = Path()
        path.addLines(points.map(at))
        if closed { path.closeSubpath() }
        return path
    }

    private func style(_ width: Double, _ dash: [CGFloat] = []) -> StrokeStyle {
        StrokeStyle(lineWidth: width * s, lineCap: .round, lineJoin: .round, dash: dash.map { $0 * s })
    }

    private func stroke(_ path: Path, _ color: Color, _ width: Double, dash: [CGFloat] = []) {
        ctx.stroke(path, with: .color(color), style: style(width, dash))
    }

    /// Clears a band around `path`: the gap that keeps parts apart.
    private func erase(around path: Path, _ width: Double) {
        var c = ctx; c.blendMode = .destinationOut
        c.stroke(path, with: .color(.black), style: style(width))
    }

    private func fill(_ path: Path, _ color: Color, gap: Double = 0.9) {
        ctx.fill(path, with: .color(color))
        if gap > 0 { erase(around: path, gap) }
    }

    /// An arrowhead at `b` and the point its shaft stops at.
    private func arrowHead(from a: SIMD3<Double>, to b: SIMD3<Double>,
                           length: Double, halfWidth: Double) -> (head: Path, base: CGPoint) {
        let p = scene.project(a), q = scene.project(b)
        let d = max(hypot(q.x - p.x, q.y - p.y), 1e-6)
        let u = CGPoint(x: (q.x - p.x) / d, y: (q.y - p.y) / d)
        let base = CGPoint(x: q.x - u.x * length, y: q.y - u.y * length)
        var head = Path()
        head.addLines([place(q),
                       place(CGPoint(x: base.x - u.y * halfWidth, y: base.y + u.x * halfWidth)),
                       place(CGPoint(x: base.x + u.y * halfWidth, y: base.y - u.x * halfWidth))])
        head.closeSubpath()
        return (head, place(base))
    }

    // MARK: Parts

    func draw() { scene.parts.forEach(draw) }

    private func draw(_ part: ReferenceIconScene.Part) {
        switch part {
        case let .box(a, b, reference):
            let faces: [(ReferenceIconScene.Face, [SIMD3<Double>])] = [
                (.left, [SIMD3(a.x, b.y, a.z), SIMD3(b.x, b.y, a.z), b, SIMD3(a.x, b.y, b.z)]),
                (.right, [SIMD3(b.x, a.y, a.z), SIMD3(b.x, b.y, a.z), b, SIMD3(b.x, a.y, b.z)]),
                (.top, [SIMD3(a.x, a.y, b.z), SIMD3(b.x, a.y, b.z), b, SIMD3(a.x, b.y, b.z)]),
            ]
            for (face, points) in faces { fill(path(points, closed: true), tone(face)) }
            if let points = faces.first(where: { $0.0 == reference })?.1 {
                stroke(path(points, closed: true), ink, 1.4, dash: [2.4, 2])
            }
        case let .cylinder(radius, bottom, top):
            // A level circle seen from this angle is an ellipse √3 as wide as high.
            let rx = radius * scene.scale * 1.2247 * s, ry = rx * 0.577
            let low = at(SIMD3(0.5, 0.5, bottom)), high = at(SIMD3(0.5, 0.5, top))
            func ellipse(_ c: CGPoint) -> Path {
                Path(ellipseIn: CGRect(x: c.x - rx, y: c.y - ry, width: 2 * rx, height: 2 * ry))
            }
            fill(ellipse(low), tone(.left), gap: 0)
            fill(Path(CGRect(x: low.x - rx, y: high.y, width: 2 * rx, height: low.y - high.y)), tone(.left), gap: 0)
            fill(ellipse(high), tone(.top))
        case let .plane(points, second):
            let quad = path(points, closed: true)
            erase(around: quad, 3.4)
            if second {
                var c = ctx; c.opacity = 0.62
                c.fill(quad, with: .color(ink))
                erase(around: quad, 0.8)
            } else {
                ctx.fill(quad, with: .color(ink))
                stroke(quad, ink, 0.8)
            }
        case let .floor(points):
            fill(path(points, closed: true), tone(.top))
        case let .axis(a, b, arrow):
            let head = arrow ? arrowHead(from: a, to: b, length: 5.4, halfWidth: 3) : nil
            var line = Path()
            line.addLines([at(a), head?.base ?? at(b)])
            erase(around: line, 5)
            stroke(line, ink, 2.3)
            if let head {
                erase(around: head.head, 2)
                ctx.fill(head.head, with: .color(ink))
            }
        case let .edge(points):
            let line = path(points)
            erase(around: line, 5)
            stroke(line, ink, 2.6)
        case let .curve(points):
            let line = path(points)
            erase(around: line, 5)
            stroke(line, curveGray, 3)
        case let .arrow(a, b):
            let (head, base) = arrowHead(from: a, to: b, length: 4.8, halfWidth: 2.9)
            var line = Path()
            line.addLines([at(a), base])
            erase(around: line, 4.6)
            stroke(line, ink, 2)
            ctx.fill(head, with: .color(ink))
        case let .turn(points):
            guard let tip = points.last else { return }
            // Drop points inside the head so the shaft ends at its base.
            let length = 4.6, t = scene.project(tip)
            var kept = Array(points.dropLast())
            while kept.count > 1, let p = kept.last.map(scene.project),
                  hypot(t.x - p.x, t.y - p.y) < length { kept.removeLast() }
            guard let last = kept.last else { return }
            let (head, base) = arrowHead(from: last, to: tip, length: length, halfWidth: 2.9)
            var line = Path()
            line.addLines(kept.map(at) + [base])
            erase(around: line, 4.4)
            erase(around: head, 2)
            stroke(line, ink, 2)
            ctx.fill(head, with: .color(ink))
        case let .arc(points):
            stroke(path(points), ink, 1.7)
        case let .guide(points):
            stroke(path(points), ink, 1.1, dash: [1.6, 2.2])
        case let .dot(p, radius):
            let c = at(p), r = (radius + 0.2) * s
            let circle = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            var clear = ctx; clear.blendMode = .destinationOut
            clear.fill(circle, with: .color(.black))
            stroke(circle, ink, 1.9)
        case let .face(points, tone, gap):
            fill(path(points, closed: true), color(tone), gap: gap)
        case let .rim(loops):
            var ring = Path()
            for loop in loops { ring.addPath(path(loop, closed: true)) }
            ctx.fill(ring, with: .color(ink), style: FillStyle(eoFill: true))
            erase(around: ring, 0.9)
        case let .wall(footprint, z):
            // One path for every strip that faces the viewer, so no seams show.
            var side = Path()
            for (a, b) in zip(footprint, footprint.dropFirst() + footprint.prefix(1))
            where (b.y - a.y) + (a.x - b.x) > 1e-6 {
                side.addPath(path([SIMD3(a.x, a.y, z.lowerBound), SIMD3(b.x, b.y, z.lowerBound),
                                   SIMD3(b.x, b.y, z.upperBound), SIMD3(a.x, a.y, z.upperBound)], closed: true))
            }
            ctx.fill(side, with: .color(tone(.left)))
        case let .tube(points, radius):
            // A sphere is √1.5 wider here than its radius along an axis.
            ctx.stroke(path(points), with: .color(tone(.left)),
                       style: StrokeStyle(lineWidth: 2 * radius * 1.2247 * scene.scale * s, lineJoin: .round))
        case let .line(points, width, gap, dash):
            let line = path(points)
            if gap > 0 { erase(around: line, gap) }
            stroke(line, ink, width, dash: dash)
        case let .spark(c, r):
            // Four points joined by curves that pinch toward the middle.
            let q = r * 0.1
            var star = Path()
            star.move(to: place(CGPoint(x: c.x, y: c.y - r)))
            star.addQuadCurve(to: place(CGPoint(x: c.x + r, y: c.y)), control: place(CGPoint(x: c.x + q, y: c.y - q)))
            star.addQuadCurve(to: place(CGPoint(x: c.x, y: c.y + r)), control: place(CGPoint(x: c.x + q, y: c.y + q)))
            star.addQuadCurve(to: place(CGPoint(x: c.x - r, y: c.y)), control: place(CGPoint(x: c.x - q, y: c.y + q)))
            star.addQuadCurve(to: place(CGPoint(x: c.x, y: c.y - r)), control: place(CGPoint(x: c.x - q, y: c.y - q)))
            star.closeSubpath()
            ctx.fill(star, with: .color(ink))
        case let .badge(p, r):
            let c = scene.project(p), k = r * 0.38
            func disc(_ r: Double) -> Path {
                let corner = place(CGPoint(x: c.x - r, y: c.y - r))
                return Path(ellipseIn: CGRect(x: corner.x, y: corner.y, width: 2 * r * s, height: 2 * r * s))
            }
            var clear = ctx; clear.blendMode = .destinationOut
            clear.fill(disc(r + 1.5), with: .color(.black))
            ctx.fill(disc(r), with: .color(ink))
            var cross = Path()
            for side in [-1.0, 1.0] {
                cross.move(to: place(CGPoint(x: c.x - k, y: c.y - side * k)))
                cross.addLine(to: place(CGPoint(x: c.x + k, y: c.y + side * k)))
            }
            erase(around: cross, 1.9)
        }
    }
}
