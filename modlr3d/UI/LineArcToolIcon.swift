import SwiftUI

/// Custom-drawn icon for the sketch rail's combined Line / Arc tool:
/// a straight segment joined to an arc, with dots at the ends and joint.
/// When selected, the part matching the current `LineArcMode` is emphasised.
struct LineArcToolIcon: View {
    let mode: LineArcMode
    let selected: Bool
    let color: Color

    /// Opacity of the de-emphasised part in Line-only / Arc-only mode.
    static let dimmedOpacity: Double = 0.2

    var body: some View {
        Canvas { ctx, size in
            // Design space is 44×44; scale uniformly to fit and centre.
            let s = min(size.width, size.height) / 44
            let ox = (size.width - 44 * s) / 2, oy = (size.height - 44 * s) / 2
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: ox + x * s, y: oy + y * s) }
            func dot(_ c: CGPoint, _ r: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: c.x - r * s, y: c.y - r * s, width: 2 * r * s, height: 2 * r * s))
            }
            let style = StrokeStyle(lineWidth: 2.4 * s, lineCap: .round, lineJoin: .round)
            let shading = GraphicsContext.Shading.color(color)

            var line = Path()
            line.move(to: p(8, 34)); line.addLine(to: p(22, 20))
            let arc = Self.arcPath(from: p(22, 20), to: p(36, 30), radius: 10 * s)

            let lineAlpha = (selected && mode == .arc) ? Self.dimmedOpacity : 1
            let arcAlpha = (selected && mode == .line) ? Self.dimmedOpacity : 1

            // Shared joint dot drawn once, at the stronger of the two parts.
            var lc = ctx; lc.opacity = lineAlpha
            lc.stroke(line, with: shading, style: style)
            lc.fill(dot(p(8, 34), 2.6), with: shading)
            var ac = ctx; ac.opacity = arcAlpha
            ac.stroke(arc, with: shading, style: style)
            ac.fill(dot(p(36, 30), 2.6), with: shading)
            var jc = ctx; jc.opacity = max(lineAlpha, arcAlpha)
            jc.fill(dot(p(22, 20), 2.2), with: shading)
        }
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

/// The Line / Arc rail button's label: icon + caption, with the shared
/// selected-tool styling.
struct LineArcToolLabel: View {
    let mode: LineArcMode
    let selected: Bool
    @Environment(\.colorScheme) private var colorScheme

    static func caption(for mode: LineArcMode) -> String {
        switch mode {
        case .automatic, .line: return L("Line")
        case .arc: return L("Arc")
        }
    }

    var body: some View {
        let ink = SelectedToolStyle.ink(active: selected, colorScheme)
        VStack(spacing: 3) {
            LineArcToolIcon(mode: mode, selected: selected, color: ink)
                .frame(width: 30, height: 30)
                .frame(width: 44, height: 30)
            // "Arc" in Arc mode, so it never reads "Line" while drawing arcs.
            Text(Self.caption(for: mode))
                .font(.system(size: 9))
                .foregroundStyle(ink)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .modifier(SelectedToolBackground(active: selected))
    }
}

/// A selected rail tool: white (dark) / primary (light) ink on a faint
/// amber tile — the viewport's selection colour, so "selected" reads the
/// same in the rail as on the model.
struct SelectedToolStyle: ViewModifier {
    let active: Bool
    @Environment(\.colorScheme) private var colorScheme

    /// Matches the viewport selection colour for sketch entities
    /// (SIMD4<Float>(1.0, 0.60, 0.0, 1) in EditorViewModel).
    static let amber = Color(red: 1.0, green: 0.60, blue: 0.0)

    static func ink(active: Bool, _ scheme: ColorScheme) -> Color {
        active && scheme == .dark ? .white : .primary
    }

    func body(content: Content) -> some View {
        content
            .foregroundStyle(Self.ink(active: active, colorScheme))
            .modifier(SelectedToolBackground(active: active))
    }
}

/// The amber tile behind a selected rail button. Light mode needs a little
/// more opacity: a paler wash all but vanishes on a white panel.
struct SelectedToolBackground: ViewModifier {
    let active: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: 10)
                .fill(active
                      ? SelectedToolStyle.amber.opacity(colorScheme == .dark ? 0.18 : 0.24)
                      : Color.clear)
        )
    }
}
