import SwiftUI

/// Which custom sketch-tool glyph to draw. Tools with a submode carry it, so
/// the rail icon follows the current mode.
enum SketchToolIconKind: Equatable {
    case lineArc(LineArcMode)
    case spline(SplineType)
    case rectangle(RectangleType)
    case circle, ellipse, polygon
    case offsetEdge, project, mirror, symbol, delete

    /// The tool's name in the rail label beside the bar.
    var railTitle: String {
        switch self {
        case .lineArc: L("Line")
        case .spline: L("Spline")
        case .rectangle: L("Rectangle")
        case .circle: L("Circle")
        case .ellipse: L("Ellipse")
        case .polygon: L("Polygon")
        case .offsetEdge: L("Offset Edge")
        case .project: L("Project")
        case .mirror: L("Mirror")
        case .symbol: L("Symbol")
        case .delete: L("Delete")
        }
    }

    /// The current submode, shown as a second, smaller line under the title.
    var modeTitle: String? {
        switch self {
        case .lineArc(let mode): mode.title
        case .spline(let type): type.title
        case .rectangle(let type): type.title
        case .circle, .ellipse, .polygon, .offsetEdge, .project, .mirror, .symbol, .delete: nil
        }
    }
}

/// Custom-drawn sketch tool icon in the "lines + dots" style: dots mark the
/// points the user drags when drawing. Drawn in a 44×44 design space
/// (y down), scaled uniformly to fit. Each glyph is four layers drawn in
/// order: fixed-dashed lines, guides, shape strokes, then dots.
struct SketchToolIcon: View {
    let kind: SketchToolIconKind
    let selected: Bool
    let color: Color

    var body: some View {
        Canvas { ctx, size in
            let g = Glyph(ctx: ctx, size: size, color: color)
            let parts = Self.parts(for: kind, g)
            for p in parts.fixed { g.stroke(p, width: 1.6, opacity: 0.7, dash: [2.5, 3]) }
            for p in parts.guides { g.stroke(p, width: 1.3, opacity: 0.6, dash: [2, 2.6]) }
            for p in parts.thin { g.stroke(p, width: 1.2) }
            for p in parts.shapes { g.stroke(p, width: 2.2) }
            for d in parts.dots { g.dot(d.0, d.1, r: parts.dotRadius) }
        }
    }

    // MARK: - Drawing helpers

    fileprivate struct Parts {
        var shapes: [Path] = [], guides: [Path] = [], fixed: [Path] = []
        /// Context strokes, drawn thinner than the shape (Project's cube).
        var thin: [Path] = []
        var dots: [(CGFloat, CGFloat)] = []
        var dotRadius: CGFloat = 2.7
    }

    /// Maps 44×44 design coordinates into the canvas and draws strokes/dots.
    fileprivate struct Glyph {
        var ctx: GraphicsContext
        let s: CGFloat, ox: CGFloat, oy: CGFloat
        let shading: GraphicsContext.Shading

        init(ctx: GraphicsContext, size: CGSize, color: Color) {
            self.ctx = ctx
            s = min(size.width, size.height) / 44
            ox = (size.width - 44 * s) / 2
            oy = (size.height - 44 * s) / 2
            shading = .color(color)
        }

        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }

        func stroke(_ path: Path, width: CGFloat, opacity: Double = 1, dash: [CGFloat] = []) {
            var c = ctx; c.opacity = opacity
            c.stroke(path, with: shading,
                     style: StrokeStyle(lineWidth: width * s, lineCap: .round, lineJoin: .round,
                                        dash: dash.map { $0 * s }))
        }

        func dot(_ x: CGFloat, _ y: CGFloat, r: CGFloat) {
            let c0 = p(x, y)
            ctx.fill(Path(ellipseIn: CGRect(x: c0.x - r * s, y: c0.y - r * s,
                                            width: 2 * r * s, height: 2 * r * s)), with: shading)
        }

        func poly(_ pts: [(CGFloat, CGFloat)], closed: Bool = false) -> Path {
            var path = Path()
            guard let first = pts.first else { return path }
            path.move(to: p(first.0, first.1))
            for q in pts.dropFirst() { path.addLine(to: p(q.0, q.1)) }
            if closed { path.closeSubpath() }
            return path
        }

        func ellipse(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: ox + (cx - rx) * s, y: oy + (cy - ry) * s,
                                   width: 2 * rx * s, height: 2 * ry * s))
        }
    }

    // MARK: - Glyphs

    fileprivate static func parts(for kind: SketchToolIconKind, _ g: Glyph) -> Parts {
        var r = Parts()
        let rect = g.poly([(8, 12), (36, 12), (36, 32), (8, 32)], closed: true)
        switch kind {
        case .lineArc(.automatic):
            r.shapes = [g.poly([(8, 34), (22, 20)]),
                        arcPath(from: g.p(22, 20), to: g.p(36, 30), radius: 10 * g.s)]
            r.dots = [(8, 34), (22, 20), (36, 30)]
        case .lineArc(.line):
            r.shapes = [g.poly([(9, 34), (35, 11)])]
            r.dots = [(9, 34), (35, 11)]
        case .lineArc(.arc):
            r.shapes = [arcPath(from: g.p(7, 31), to: g.p(37, 31), radius: 15 * g.s)]
            r.guides = [g.poly([(7, 31), (37, 31)])]
            r.dots = [(7, 31), (37, 31), (22, 16)]
        case .spline(.fit):
            var c = Path()
            c.move(to: g.p(7, 33))
            c.addCurve(to: g.p(22, 22), control1: g.p(12, 14), control2: g.p(18, 12))
            // SVG `S`: first control reflects the previous second control about (22,22).
            c.addCurve(to: g.p(37, 11), control1: g.p(26, 32), control2: g.p(32, 30))
            r.shapes = [c]
            r.dots = [(7, 33), (22, 22), (37, 11)]
        case .spline(.control):
            var c = Path()
            c.move(to: g.p(7, 34))
            c.addCurve(to: g.p(37, 10), control1: g.p(12, 8), control2: g.p(32, 36))
            r.shapes = [c]
            r.fixed = [g.poly([(7, 34), (12, 8), (32, 36), (37, 10)])]
            r.dots = [(7, 34), (12, 8), (32, 36), (37, 10)]
        case .rectangle(.diagonal):
            r.shapes = [rect]
            r.guides = [g.poly([(8, 32), (36, 12)])]
            r.dots = [(8, 32), (36, 12)]
        case .rectangle(.center):
            r.shapes = [rect]
            r.guides = [g.poly([(22, 22), (36, 12)])]
            r.dots = [(22, 22), (36, 12)]
        case .rectangle(.threePoint):
            r.shapes = [rect]
            r.guides = [g.poly([(8, 32), (36, 32), (36, 12)])]
            r.dots = [(8, 32), (36, 32), (36, 12)]
        case .circle:
            r.shapes = [g.ellipse(22, 22, 13, 13)]
            r.guides = [g.poly([(22, 22), (31.2, 12.8)])]
            r.dots = [(22, 22), (31.2, 12.8)]
        case .ellipse:
            r.shapes = [g.ellipse(22, 22, 15, 9)]
            r.guides = [g.poly([(22, 22), (37, 22)]), g.poly([(22, 22), (22, 13)])]
            r.dots = [(22, 22), (37, 22), (22, 13)]
        case .polygon:
            let pts: [(CGFloat, CGFloat)] = (0..<6).map { k in
                let a = (-90 + 60 * CGFloat(k)) * .pi / 180
                return (22 + 14 * cos(a), 22 + 14 * sin(a))
            }
            r.shapes = [g.poly(pts, closed: true)]
            r.guides = [g.poly([(22, 22), (22, 8)])]
            r.dots = [(22, 22), (22, 8)]
        case .offsetEdge:
            // The original and its offset copy: the same shape, scaled.
            func hexagon(_ radius: CGFloat) -> Path {
                g.poly((0..<6).map { k in
                    let a = (-90 + 60 * CGFloat(k)) * .pi / 180
                    return (22 + radius * cos(a), 22 + radius * sin(a))
                }, closed: true)
            }
            r.shapes = [hexagon(7.5)]
            r.fixed = [hexagon(15.5)]
        case .project:
            // A body's bottom edges dropped onto the sketch plane: the cube is
            // thin context; the projected edges match the footprint's weight.
            r.thin = [g.poly([(22, 4), (31, 8.5), (22, 13), (13, 8.5)], closed: true),
                      g.poly([(13, 8.5), (13, 17.5)]), g.poly([(31, 8.5), (31, 17.5)]),
                      g.poly([(22, 13), (22, 22)])]
            r.shapes = [g.poly([(13, 17.5), (22, 22), (31, 17.5)]),
                        g.poly([(13, 32), (22, 27.5), (31, 32), (22, 36.5)], closed: true)]
            r.fixed = [g.poly([(13, 17.5), (13, 32)]), g.poly([(31, 17.5), (31, 32)])]
        case .mirror:
            r.shapes = [g.poly([(18, 12), (6, 32), (18, 32)], closed: true),
                        g.poly([(26, 12), (38, 32), (26, 32)], closed: true)]
            r.fixed = [g.poly([(22, 5), (22, 39)])]
        case .symbol:
            r.shapes = [g.poly([(8, 15), (29, 15), (29, 36), (8, 36)], closed: true),
                        g.poly([(14, 9), (35, 9), (35, 30)])]
            r.guides = [g.poly([(14, 9), (14, 15)]), g.poly([(35, 30), (29, 30)])]
            r.dots = [(18.5, 25.5)]
            r.dotRadius = 2.2
        case .delete:
            r.shapes = [g.poly([(9, 12), (35, 12)]),
                        g.poly([(18, 12), (18, 8), (26, 8), (26, 12)]),
                        g.poly([(12, 12), (14, 36), (30, 36), (32, 12)]),
                        g.poly([(19, 18), (19, 30)]),
                        g.poly([(25, 18), (25, 30)])]
        }
        return r
    }

    /// SVG `A r r 0 0 1` (small arc, clockwise on a y-down screen) from a to b.
    private static func arcPath(from a: CGPoint, to b: CGPoint, radius r: CGFloat) -> Path {
        let mx = (a.x + b.x) / 2, my = (a.y + b.y) / 2
        let dx = b.x - a.x, dy = b.y - a.y
        let d = hypot(dx, dy)
        let h = sqrt(max(r * r - d * d / 4, 0))
        // Centre to the right of a→b (y-down) gives a clockwise small arc bulging left/up.
        let cx = mx - dy / d * h, cy = my + dx / d * h
        let start = atan2(a.y - cy, a.x - cx), end = atan2(b.y - cy, b.x - cx)
        var path = Path()
        path.move(to: a)
        // In y-down coordinates, clockwise on screen = increasing angle = `clockwise: false`.
        path.addArc(center: CGPoint(x: cx, y: cy), radius: r,
                    startAngle: .radians(start), endAngle: .radians(end), clockwise: false)
        return path
    }
}
