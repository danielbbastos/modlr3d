//
//  BooleanBadgeOverlay.swift
//  modlr3d
//
//  The round badge on each body an armed Subtract or Intersect has picked:
//  which set the body is in, and a tap moves it to the other. Subtract shows
//  plus on the bodies cut from and minus on the bodies to cut; Intersect an
//  overlap symbol on both. Placed at each body's bounds centre, kept apart
//  (`BooleanBadgeLayout`), and projected again each camera move via
//  `cameraEpoch`. Only the badges take taps.
//

import SwiftUI

struct BooleanBadgeOverlay: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        let _ = viewModel.cameraEpoch
        let _ = viewModel.session.changeCount
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if let kind = viewModel.armedBooleanTool?.kind {
                ForEach(viewModel.booleanBadges()) { badge in
                    BooleanBadgeButton(kind: kind, badge: badge) { viewModel.flipBooleanBody(badge.id) }
                        .position(badge.center)
                }
            }
        }
        // The Metal viewport is full-bleed; match its coordinates.
        .ignoresSafeArea()
    }
}

private struct BooleanBadgeButton: View {
    let kind: BooleanKind
    let badge: EditorViewModel.BooleanBadge
    let action: () -> Void

    private var symbol: String {
        switch kind {
        case .subtract: badge.primary ? "plus" : "minus"
        default: "square.on.square.intersection.dashed"
        }
    }

    private var setName: String {
        BooleanToolText.listTitle(kind, primary: badge.primary)
    }

    private var otherSetName: String {
        BooleanToolText.listTitle(kind, primary: !badge.primary)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: kind == .subtract ? 14 : 12, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: BooleanBadgeLayout.diameter, height: BooleanBadgeLayout.diameter)
                .background(Circle().fill(badge.primary ? Color.indigo : Color.teal))
                .overlay(Circle().stroke(.white.opacity(0.85), lineWidth: 1.5))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("\(badge.name), \(setName)"))
        .accessibilityHint(L("Moves it to \(otherSetName)"))
        .accessibilityIdentifier("BooleanBadge-\(badge.name)")
    }
}
