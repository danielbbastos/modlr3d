//
//  RotateAxisBadgeOverlay.swift
//  modlr3d
//
//  On-canvas badges for Rotate Around Axis: white pills with a cyan ring on
//  picked items (bodies, faces, edges) and a purple ring on the active axis.
//  Placed via `BooleanBadgeLayout` and reprojected each camera move.
//

import SwiftUI

struct RotateAxisBadgeOverlay: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        let _ = viewModel.cameraEpoch
        let _ = viewModel.session.changeCount
        ZStack(alignment: .topLeading) {
            Color.clear.allowsHitTesting(false)
            if viewModel.isRotateAroundAxisOpen {
                ForEach(viewModel.rotateAroundAxisBadges()) { badge in
                    RotateAxisBadgeButton(badge: badge) {
                        switch badge.kind {
                        case .item(let index, _):
                            viewModel.tapRotateAroundAxisItemBadge(at: index)
                        case .axis:
                            viewModel.tapRotateAroundAxisAxisBadge()
                        }
                    }
                    .position(badge.center)
                }
            }
        }
        .ignoresSafeArea()
    }
}

private struct RotateAxisBadgeButton: View {
    let badge: EditorViewModel.RotateAroundAxisBadge
    let action: () -> Void

    private var isAxis: Bool {
        if case .axis = badge.kind { return true }
        return false
    }

    private var ringColor: Color {
        isAxis ? .purple : .cyan
    }

    private var accessibilityID: String {
        switch badge.kind {
        case .item(let index, _):
            return "RotateAxisItemBadge-\(index)"
        case .axis:
            return "RotateAxisAxisBadge"
        }
    }

    var body: some View {
        Button(action: action) {
            badgeGlyph
                .frame(width: BooleanBadgeLayout.diameter, height: BooleanBadgeLayout.diameter)
                .background(Circle().fill(Color.white))
                .overlay(Circle().stroke(ringColor, lineWidth: 2))
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge.label)
        .accessibilityIdentifier(accessibilityID)
    }

    @ViewBuilder
    private var badgeGlyph: some View {
        if isAxis {
            ZStack {
                Circle()
                    .stroke(Color.purple, lineWidth: 1.6)
                    .frame(width: 14, height: 14)
                Circle()
                    .fill(Color.purple)
                    .frame(width: 4.5, height: 4.5)
            }
        } else {
            ZStack {
                Image(systemName: "cube")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color(white: 0.15))
                    .offset(y: -1)
                RotateBadgeArc()
                    .stroke(Color.cyan, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .frame(width: 21, height: 21)
            }
        }
    }
}

private struct RotateBadgeArc: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.44
        var path = Path()
        let start = Angle.degrees(25)
        let end = Angle.degrees(155)
        path.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
        let tipAngle = end.radians
        let tip = CGPoint(
            x: center.x + radius * CGFloat(cos(tipAngle)),
            y: center.y + radius * CGFloat(sin(tipAngle))
        )
        let tangent = CGVector(dx: -CGFloat(sin(tipAngle)), dy: CGFloat(cos(tipAngle)))
        let radial = CGVector(dx: CGFloat(cos(tipAngle)), dy: CGFloat(sin(tipAngle)))
        let back: CGFloat = 3.5
        let spread: CGFloat = 2.6
        path.move(to: CGPoint(
            x: tip.x - tangent.dx * back + radial.dx * spread,
            y: tip.y - tangent.dy * back + radial.dy * spread
        ))
        path.addLine(to: tip)
        path.addLine(to: CGPoint(
            x: tip.x - tangent.dx * back - radial.dx * spread,
            y: tip.y - tangent.dy * back - radial.dy * spread
        ))
        return path
    }
}
