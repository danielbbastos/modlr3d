import SwiftUI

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

/// The amber tile behind a selected rail button (radius nests inside the
/// rail's 18pt corners at its 4pt inset). Light mode needs a little
/// more opacity: a paler wash all but vanishes on a white panel.
struct SelectedToolBackground: ViewModifier {
    let active: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background(
            RoundedRectangle(cornerRadius: 14)
                .fill(active
                      ? SelectedToolStyle.amber.opacity(colorScheme == .dark ? 0.18 : 0.24)
                      : Color.clear)
        )
    }
}
