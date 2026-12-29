//
//  GizmoPill.swift
//  modlr3d
//
//  The one look every pill beside a draggable arrow or ring has: a small
//  upright capsule, blue with white text for the active value, neutral
//  material for menus, inactive axes and typing fields, red when the result
//  cannot be built. Also where a row of them sits beside its arrow.
//

import SwiftUI

/// How a gizmo pill is filled.
nonisolated enum GizmoPillTone: Equatable, Sendable {
    /// Neutral material: menus, toggles that are off, inactive axes.
    case neutral
    /// The active value, or a toggle that is on.
    case active
    /// The current value cannot be built.
    case failed

    var fill: Color? {
        switch self {
        case .neutral: nil
        case .active: .blue
        case .failed: .red
        }
    }
}

extension View {
    /// The capsule itself, behind a label, menu or text field.
    func gizmoPillBackground(_ tone: GizmoPillTone = .neutral) -> some View {
        background(tone.fill.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.regularMaterial), in: Capsule())
            .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
    }
}

/// A pill's text (with the up-down chevron when it opens a menu).
struct GizmoPillLabel: View {
    let text: String
    var tone: GizmoPillTone = .neutral
    var menu = false

    var body: some View {
        HStack(spacing: 3) {
            Text(text)
            if menu {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
        }
        .font(.caption.monospacedDigit().weight(.semibold))
        .foregroundStyle(tone == .neutral ? Color.primary : Color.white)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .gizmoPillBackground(tone)
        // Taller than it looks, for the finger.
        .frame(minHeight: 32)
        .contentShape(Rectangle())
    }
}

/// Places its content upright beside `anchor`, out along `direction`, so its
/// nearest edge clears the arrow by `gap` whatever the content's size.
struct GizmoPillPlacement: Layout {
    var anchor: CGPoint
    var direction: CGVector
    var gap: CGFloat = Self.arrowGap

    /// Clears a gizmo arrow, so the arrow can still be grabbed.
    static let arrowGap: CGFloat = 26

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let centre = Self.centre(size: subview.sizeThatFits(.unspecified),
                                     anchor: anchor, direction: direction, gap: gap)
            subview.place(at: CGPoint(x: bounds.minX + centre.x, y: bounds.minY + centre.y),
                          anchor: .center, proposal: .unspecified)
        }
    }

    /// The content's centre: out along `direction` until the anchor is `gap`
    /// clear of the content's box, sideways or up and down.
    nonisolated static func centre(size: CGSize, anchor: CGPoint, direction: CGVector, gap: CGFloat) -> CGPoint {
        let dx = abs(direction.dx), dy = abs(direction.dy)
        let across = dx > 1e-6 ? (size.width / 2 + gap) / dx : .greatestFiniteMagnitude
        let along = dy > 1e-6 ? (size.height / 2 + gap) / dy : .greatestFiniteMagnitude
        let reach = min(across, along)
        guard reach < .greatestFiniteMagnitude else {
            return CGPoint(x: anchor.x, y: anchor.y - size.height / 2 - gap)
        }
        return CGPoint(x: anchor.x + direction.dx * reach, y: anchor.y + direction.dy * reach)
    }
}
