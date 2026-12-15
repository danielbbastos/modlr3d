import SwiftUI

/// Which custom sketch-tool glyph to draw. Tools with a submode carry it, so
/// the rail icon follows the current mode.
enum SketchToolIconKind: Equatable {
    case lineArc(LineArcMode)
    case spline(SplineType)
    case rectangle(RectangleType)
    case circle, ellipse, polygon
    case offsetEdge, project, mirror, symbol, delete
    case exitSketch, normalToSketch, more, construct, dimension, disconnect
    /// The sketch rail's Sketch button and the rows of the menu it opens.
    case sketchMenu, renameSketch, moveSketchToPlane, mergeSketches, newSketchHere
    case constraint(SketchConstraintKind)
    /// Body-mode left rail: Sketch, the Modify / Transform / Reference
    /// groups, Measure and Material.
    case railSketch, railModify, railTransform, railReference, railMeasure, railMaterial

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
        case .exitSketch: L("Exit Sketch")
        case .normalToSketch: L("Normal to Sketch")
        case .more: L("More")
        case .construct: L("Construct")
        case .dimension: L("Dimension")
        case .disconnect: L("Disconnect")
        case .sketchMenu: L("Sketch")
        case .renameSketch: L("Rename")
        case .moveSketchToPlane: L("Move to Plane")
        case .mergeSketches: L("Merge Sketches")
        case .newSketchHere: L("New Sketch on Same Plane")
        case .constraint(let kind): Self.constraintTitle(kind)
        case .railSketch: L("Sketch")
        case .railModify: L("Modify")
        case .railTransform: L("Transform")
        case .railReference: L("Reference")
        case .railMeasure: L("Measure")
        case .railMaterial: L("Material")
        }
    }

    static func constraintTitle(_ kind: SketchConstraintKind) -> String {
        switch kind {
        case .coincident: L("Coincident")
        case .horizontal: L("Horizontal")
        case .vertical: L("Vertical")
        case .parallel: L("Parallel")
        case .perpendicular: L("Perpendicular")
        case .tangent: L("Tangent")
        case .fixed: L("Lock")
        case .equalLength: L("Equal Length")
        case .equalRadius: L("Equal Radius")
        case .concentric: L("Concentric")
        case .midpoint: L("Midpoint")
        case .symmetric: L("Symmetric")
        case .colinear: L("Collinear")
        }
    }

    /// The current submode, shown as a second, smaller line under the title.
    var modeTitle: String? {
        switch self {
        case .lineArc(let mode): mode.title
        case .spline(let type): type.title
        case .rectangle(let type): type.title
        default: nil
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
            for p in parts.punched {
                // Clear the strokes beneath (the glyph's own layer, so the
                // button's plain or amber background shows through), then outline.
                var c = ctx; c.blendMode = .destinationOut
                c.fill(p, with: .color(.black))
                g.stroke(p, width: 1.8)
            }
            for p in parts.punchedThin { g.stroke(p, width: 1.2) }
        }
    }

    // MARK: - Drawing helpers

    fileprivate struct Parts {
        var shapes: [Path] = [], guides: [Path] = [], fixed: [Path] = []
        /// Context strokes, drawn thinner than the shape (Project's cube).
        var thin: [Path] = []
        var dots: [(CGFloat, CGFloat)] = []
        var dotRadius: CGFloat = 2.7
        /// Drawn last: each path first erases what lies under it (an overlapping
        /// hand covering the square's edge), then is stroked; `punchedThin` are
        /// thin details on top of those.
        var punched: [Path] = [], punchedThin: [Path] = []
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

        /// A path built in design (or a glyph's own local) coordinates, placed
        /// by `t` (an SVG-style transform into design space), then into the canvas.
        func design(_ path: Path, _ t: CGAffineTransform = .identity) -> Path {
            path.applying(t.concatenating(CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: ox, ty: oy)))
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
            // A cylinder's footprint dropped onto the sketch plane: the body is
            // thin context, the projected circle the shape.
            var front = Path()
            for k in 0...24 {
                let a = CGFloat.pi - CGFloat.pi * CGFloat(k) / 24
                let q = g.p(22 + 10 * cos(a), 19 + 4 * sin(a))
                if k == 0 { front.move(to: q) } else { front.addLine(to: q) }
            }
            r.thin = [g.ellipse(22, 9, 10, 4), g.poly([(12, 9), (12, 19)]),
                      g.poly([(32, 9), (32, 19)]), front]
            r.guides = [g.poly([(12, 19), (12, 31)]), g.poly([(32, 19), (32, 31)])]
            r.shapes = [g.ellipse(22, 31, 10, 4)]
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
        case .exitSketch:
            r.shapes = [g.poly([(10, 34), (12, 26), (26, 12), (32, 18), (18, 32)], closed: true),
                        g.poly([(23, 15), (29, 21)])]
            r.fixed = [g.poly([(7, 7), (37, 37)])]
        case .normalToSketch:
            r.shapes = [g.poly([(5, 34), (13, 25), (39, 25), (31, 34)], closed: true),
                        g.poly([(22, 29.5), (22, 8)]),
                        g.poly([(17, 13), (22, 8), (27, 13)])]
            r.dots = [(22, 29.5)]
            r.dotRadius = 2.2
        case .more:
            r.dots = [(11, 22), (22, 22), (33, 22)]
            r.dotRadius = 2.8
        case .construct:
            r.fixed = [rect]
            r.dots = [(8, 32), (36, 12)]
        case .dimension:
            r.shapes = [g.poly([(8, 28), (36, 28)])]
            r.thin = [g.poly([(8, 22), (8, 34)]), g.poly([(36, 22), (36, 34)]),
                      g.poly([(13, 25), (8, 28), (13, 31)]), g.poly([(31, 25), (36, 28), (31, 31)])]
        case .disconnect:
            r.shapes = [g.poly([(6, 32), (18, 24)]), g.poly([(26, 20), (38, 12)])]
            r.dots = [(18, 24), (26, 20)]
            r.dotRadius = 2.4
        case .sketchMenu:
            // A frame with the sketch's origin and axes.
            r.shapes = [g.poly([(6, 12), (6, 6), (12, 6)]), g.poly([(32, 6), (38, 6), (38, 12)]),
                        g.poly([(38, 32), (38, 38), (32, 38)]), g.poly([(12, 38), (6, 38), (6, 32)])]
            r.thin = [g.poly([(14, 30), (30, 30)]), g.poly([(14, 30), (14, 14)])]
            r.dots = [(14, 30)]
            r.dotRadius = 2.4
        case .renameSketch:
            r.shapes = [g.poly([(5, 14), (29, 14), (39, 22), (29, 30), (5, 30)], closed: true)]
            r.thin = [g.poly([(10, 22), (21, 22)])]
            r.dots = [(30, 22)]
            r.dotRadius = 2.0
        case .moveSketchToPlane:
            r.shapes = [g.poly([(5, 5), (27, 5), (27, 27), (5, 27)], closed: true)]
            let t = CGAffineTransform(scaleX: 0.95, y: 0.95)
                .concatenating(CGAffineTransform(rotationAngle: -38 * .pi / 180))
                .concatenating(CGAffineTransform(translationX: 20, y: 19))
            r.punched = [g.design(handPath, t)]
            r.punchedThin = [g.design(handCreases, t)]
        case .mergeSketches:
            r.shapes = [g.poly([(6, 10), (22, 22)]), g.poly([(6, 34), (22, 22)]),
                        g.poly([(22, 22), (38, 22)]), g.poly([(33, 17), (38, 22), (33, 27)])]
            r.dots = [(6, 10), (6, 34), (22, 22)]
            r.dotRadius = 2.4
        case .newSketchHere:
            r.fixed = [g.poly([(4, 4), (40, 4), (40, 40), (4, 40)], closed: true)]
            let t = CGAffineTransform(translationX: -23, y: -20)
                .concatenating(CGAffineTransform(scaleX: 0.7, y: 0.7))
                .concatenating(CGAffineTransform(translationX: 22, y: 22))
            func local(_ pts: [(CGFloat, CGFloat)], closed: Bool = false) -> Path {
                var path = Path()
                path.addLines(pts.map { CGPoint(x: $0.0, y: $0.1) })
                if closed { path.closeSubpath() }
                return g.design(path, t)
            }
            r.shapes = [local([(8, 36), (10, 28), (24, 14), (30, 20), (16, 34)], closed: true),
                        local([(21, 17), (27, 23)]),
                        local([(33, 4), (33, 14)]), local([(28, 9), (38, 9)])]
        case .constraint(let kind):
            constraintParts(kind, g, &r)
        case .railSketch, .railModify, .railTransform, .railReference, .railMeasure, .railMaterial:
            railParts(kind, g, &r)
        }
        return r
    }

    /// Body-mode left rail glyphs, in the sketch tools' line-and-dot style.
    fileprivate static func railParts(_ kind: SketchToolIconKind, _ g: Glyph, _ r: inout Parts) {
        switch kind {
        case .railSketch:
            // Exit Sketch's pencil without the dashed strike-through.
            r.shapes = [g.poly([(10, 34), (12, 26), (26, 12), (32, 18), (18, 32)], closed: true),
                        g.poly([(23, 15), (29, 21)])]
        case .railModify:
            // An isometric block with its top front corner cut away.
            func q(_ x: CGFloat, _ z: CGFloat, _ y: CGFloat) -> (CGFloat, CGFloat) {
                (22 + 14 * (x - z), 7 + 7.98 * (x + z) + 16 * (1 - y))
            }
            r.shapes = [g.poly([q(0, 0, 1), q(1, 0, 1), q(1, 0.5, 1), q(0.5, 0.5, 1), q(0.5, 1, 1), q(0, 1, 1)],
                               closed: true),
                        g.poly([q(1, 0, 1), q(1, 0, 0), q(1, 1, 0), q(1, 1, 0.5), q(1, 0.5, 0.5), q(1, 0.5, 1)]),
                        g.poly([q(0, 1, 1), q(0, 1, 0), q(1, 1, 0)]),
                        g.poly([q(0.5, 1, 1), q(0.5, 1, 0.5), q(1, 1, 0.5)])]
            r.thin = [g.poly([q(0.5, 0.5, 1), q(0.5, 0.5, 0.5), q(1, 0.5, 0.5)]),
                      g.poly([q(0.5, 0.5, 0.5), q(0.5, 1, 0.5)])]
            r.dots = [q(0.5, 0.5, 0.5)]
            r.dotRadius = 2
        case .railTransform:
            // The move.3d axes: up, and down to either side, from an origin dot.
            let o: (CGFloat, CGFloat) = (22, 24)
            for end: (CGFloat, CGFloat) in [(22, 5), (6, 34), (38, 34)] {
                r.shapes.append(g.poly([o, end]))
                r.shapes.append(arrowHead(g, at: end, from: o, length: 5))
            }
            r.dots = [o]
            r.dotRadius = 2.6
        case .railReference:
            // A dashed plane with an axis through it.
            r.fixed = [g.poly([(5, 32), (15, 20), (39, 20), (29, 32)], closed: true)]
            r.shapes = [g.poly([(22, 5), (22, 39)])]
            r.dots = [(22, 26)]
            r.dotRadius = 2.4
        case .railMeasure:
            // A set square with its cut-out and scale ticks.
            r.shapes = [g.poly([(8, 37), (8, 7), (38, 37)], closed: true)]
            r.thin = [g.poly([(14, 31), (14, 22), (23, 31)], closed: true)]
                + ([14, 20, 26, 32] as [CGFloat]).map { x in g.poly([(x, 37), (x, 34)]) }
            r.dots = [(8, 37)]
            r.dotRadius = 2
        case .railMaterial:
            // A paint palette: thumb notch, three ring wells and one dot.
            var palette = Path()
            palette.move(to: CGPoint(x: 22, y: 6))
            palette.addCurve(to: CGPoint(x: 5, y: 22), control1: CGPoint(x: 10, y: 6), control2: CGPoint(x: 5, y: 14))
            palette.addCurve(to: CGPoint(x: 22, y: 38), control1: CGPoint(x: 5, y: 32), control2: CGPoint(x: 13, y: 38))
            palette.addCurve(to: CGPoint(x: 25.5, y: 32), control1: CGPoint(x: 26, y: 38), control2: CGPoint(x: 27.5, y: 35))
            palette.addCurve(to: CGPoint(x: 29, y: 26.5), control1: CGPoint(x: 23.5, y: 29), control2: CGPoint(x: 25.5, y: 26.5))
            palette.addLine(to: CGPoint(x: 32, y: 26.5))
            palette.addCurve(to: CGPoint(x: 39, y: 19.5), control1: CGPoint(x: 36, y: 26.5), control2: CGPoint(x: 39, y: 23.5))
            palette.addCurve(to: CGPoint(x: 22, y: 6), control1: CGPoint(x: 39, y: 11.5), control2: CGPoint(x: 32, y: 6))
            palette.closeSubpath()
            r.shapes = [g.design(palette)]
            r.thin = [g.ellipse(21.5, 12.5, 2.6, 2.6), g.ellipse(30.5, 15, 2.6, 2.6), g.ellipse(12.5, 27.5, 2.6, 2.6)]
            r.dots = [(14, 18.5)]
            r.dotRadius = 2.6
        default:
            break
        }
    }

    /// An open arrowhead at `tip`, pointing away from `from` (design units).
    private static func arrowHead(_ g: Glyph, at tip: (CGFloat, CGFloat), from: (CGFloat, CGFloat),
                                  length l: CGFloat) -> Path {
        let dx = tip.0 - from.0, dy = tip.1 - from.1
        let n = (dx * dx + dy * dy).squareRoot()
        let ux = dx / n, uy = dy / n
        return g.poly([(tip.0 - ux * l - uy * l, tip.1 - uy * l + ux * l), tip,
                       (tip.0 - ux * l + uy * l, tip.1 - uy * l - ux * l)])
    }

    /// Constraint glyphs (right rail). Exhaustive over the solver's kinds.
    fileprivate static func constraintParts(_ kind: SketchConstraintKind, _ g: Glyph, _ r: inout Parts) {
        switch kind {
        case .coincident:
            r.shapes = [g.poly([(7, 31), (22, 22)]), g.poly([(22, 22), (31, 7)])]
            r.dots = [(22, 22)]; r.dotRadius = 3.4
        case .horizontal:
            r.fixed = [g.poly([(9, 30), (35, 14)])]
            r.shapes = [g.poly([(9, 30), (35, 30)])]
            r.dots = [(9, 30), (35, 30)]
        case .vertical:
            r.fixed = [g.poly([(14, 35), (30, 9)])]
            r.shapes = [g.poly([(14, 35), (14, 9)])]
            r.dots = [(14, 35), (14, 9)]
        case .parallel:
            r.shapes = [g.poly([(7, 25), (25, 7)]), g.poly([(19, 37), (37, 19)])]
        case .perpendicular:
            r.shapes = [g.poly([(8, 34), (37, 34)]), g.poly([(15, 34), (15, 7)])]
            r.thin = [g.poly([(15, 27), (22, 27), (22, 34)])]
        case .tangent:
            r.shapes = [g.ellipse(19, 25, 11, 11), g.poly([(4, 14), (38, 14)])]
            r.dots = [(19, 14)]
        case .fixed:
            var shackle = g.poly([(16, 21), (16, 16)])
            shackle.addPath(arcPath(from: g.p(16, 16), to: g.p(28, 16), radius: 6 * g.s))
            shackle.addLine(to: g.p(28, 16))
            shackle.addLine(to: g.p(28, 21))
            r.shapes = [g.poly([(12, 21), (32, 21), (32, 36), (12, 36)], closed: true), shackle]
            r.dots = [(22, 28.5)]; r.dotRadius = 2.2
        case .equalLength:
            r.shapes = [g.poly([(7, 14), (37, 14)]), g.poly([(7, 30), (37, 30)])]
            r.thin = [g.poly([(19.5, 10), (21.5, 18)]), g.poly([(23.5, 10), (25.5, 18)]),
                      g.poly([(19.5, 26), (21.5, 34)]), g.poly([(23.5, 26), (25.5, 34)])]
        case .equalRadius:
            r.shapes = [g.ellipse(12, 22, 8, 8), g.ellipse(32, 22, 8, 8)]
            r.guides = [g.poly([(12, 22), (17.7, 16.3)]), g.poly([(32, 22), (37.7, 16.3)])]
            r.dots = [(12, 22), (32, 22)]; r.dotRadius = 2.2
        case .concentric:
            r.shapes = [g.ellipse(22, 22, 14, 14), g.ellipse(22, 22, 7, 7)]
            r.dots = [(22, 22)]; r.dotRadius = 2.4
        case .midpoint:
            r.shapes = [g.poly([(7, 33), (37, 11)])]
            r.thin = [g.poly([(5.2, 30.6), (8.8, 35.4)]), g.poly([(35.2, 8.6), (38.8, 13.4)])]
            r.dots = [(22, 22)]; r.dotRadius = 3.4
        case .symmetric:
            r.fixed = [g.poly([(22, 4), (22, 40)])]
            r.guides = [g.poly([(10, 15), (34, 15)])]
            r.shapes = [g.poly([(7, 32), (15, 24)]), g.poly([(37, 32), (29, 24)])]
            r.dots = [(10, 15), (34, 15)]
        case .colinear:
            r.shapes = [g.poly([(6, 35), (17, 26)]), g.poly([(27, 18), (38, 9)])]
            r.fixed = [g.poly([(17, 26), (27, 18)])]
            r.dots = [(17, 26), (27, 18)]; r.dotRadius = 2.2
        }
    }

    /// A pointing hand in its own coordinates: fingertip at the origin,
    /// pointing up, body below. Reusable so other glyphs can place it.
    static var handPath: Path {
        var h = Path()
        func q(_ cx: CGFloat, _ cy: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            h.addQuadCurve(to: CGPoint(x: x, y: y), control: CGPoint(x: cx, y: cy))
        }
        func l(_ x: CGFloat, _ y: CGFloat) { h.addLine(to: CGPoint(x: x, y: y)) }
        h.move(to: CGPoint(x: -2.5, y: 14.5))
        l(-2.5, 1.5); q(-2.5, -1, 0, -1); q(2.5, -1, 2.5, 1.5)
        l(2.5, 9); q(2.5, 7, 4.3, 7); q(6.1, 7, 6.1, 9)
        l(6.1, 10); q(6.1, 8.3, 7.9, 8.3); q(9.7, 8.3, 9.7, 10.3)
        l(9.7, 15.5); q(9.7, 21.5, 4, 21.5)
        l(0, 21.5); q(-3.5, 21.5, -5.6, 18.6)
        l(-8.6, 14); q(-9.6, 12, -7.9, 11.2); q(-6.3, 10.6, -4.9, 12.2)
        h.closeSubpath()
        return h
    }

    /// The knuckle creases inside `handPath`, same coordinates.
    static var handCreases: Path {
        var c = Path()
        c.move(to: CGPoint(x: 2.5, y: 9)); c.addLine(to: CGPoint(x: 2.5, y: 12))
        c.move(to: CGPoint(x: 6.1, y: 10)); c.addLine(to: CGPoint(x: 6.1, y: 12.5))
        return c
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

/// A rail row's caption beside the bar: the tool name, plus an optional
/// smaller secondary line (the current submode, or a constraint's
/// prerequisite), on a small material tile so it reads over the viewport.
struct RailLabel: View {
    let title: String
    let mode: String?
    let trailing: Bool
    var dimmed: Bool = false
    /// Smaller type for the compact constraint rail.
    var compact: Bool = false
    /// An amber count capsule beside the title (the Sketch button: other
    /// sketches on the same plane).
    var badge: Int? = nil

    var body: some View {
        VStack(alignment: trailing ? .trailing : .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: compact ? 10 : 11, weight: .medium))
                    .foregroundStyle(dimmed ? .secondary : .primary)
                if let badge {
                    Text("\(badge)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(SelectedToolStyle.amber, in: Capsule())
                }
            }
            if let mode {
                Text(mode)
                    .font(.system(size: compact ? 8 : 9))
                    .foregroundStyle(.secondary)
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
    }
}
