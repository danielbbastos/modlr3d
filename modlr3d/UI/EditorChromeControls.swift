//
//  EditorChromeControls.swift
//  modlr3d
//
//  Floating viewport chrome shared by the editor's corner clusters and side
//  panels: the material chip look (the same capsule as `GridSizeButton`) and
//  a side-panel wrapper the person can widen by dragging its inner edge.
//  (`pointerStyle(.columnResize)` is macOS-only API, so the grip uses the
//  iPad pointer's `hoverEffect` highlight.)
//

import SwiftUI
import UIKit

extension View {
    /// The floating chip look of `GridSizeButton`: a material capsule with a
    /// hairline stroke, tinted while `selected` (its panel is open).
    func chromeChip(selected: Bool = false) -> some View {
        self
            .foregroundStyle(selected ? Color.blue : Color.primary)
            .background(.regularMaterial, in: Capsule())
            .background(selected ? Color.blue.opacity(0.16) : Color.clear, in: Capsule())
            .overlay(Capsule().stroke(.quaternary, lineWidth: 0.5))
            .contentShape(Capsule())
    }
}

/// A full-height side panel (History on the left, Items on the right) whose
/// width the person drags from its inner edge. The width persists through the
/// caller's `@AppStorage` binding; `clampedWidth` is the one rule for what is
/// shown, so the caller can push its corner cluster by the same amount.
struct ResizableSidePanel<Content: View>: View {
    static var minWidth: CGFloat { 290 }
    static var maxWidth: CGFloat { 580 }
    /// Viewport width a panel always leaves free.
    static var margin: CGFloat { 120 }

    /// The edge of the viewport the panel is anchored to; the grip sits on
    /// the opposite (inner) edge.
    let edge: HorizontalEdge
    @Binding var width: Double
    /// The viewport's width, for the upper clamp.
    let availableWidth: CGFloat
    /// Narrowest and widest the panel may be dragged (before the viewport clamp).
    var widthRange: ClosedRange<CGFloat> = ResizablePanelWidth.defaultRange
    @ViewBuilder let content: () -> Content

    @State private var dragStartWidth: CGFloat?

    var body: some View {
        let shown = ResizablePanelWidth.clamped(width, available: availableWidth, range: widthRange)
        content()
            .frame(width: shown)
            .frame(maxHeight: .infinity, alignment: .top)
            .overlay(alignment: edge == .leading ? .trailing : .leading) {
                grip(shown: shown)
                    .offset(x: edge == .leading ? 10 : -10)
            }
    }

    private func grip(shown: CGFloat) -> some View {
        ZStack {
            Color.clear
            Capsule()
                .fill(Color(uiColor: .secondaryLabel))
                .frame(width: 4, height: 36)
        }
        .frame(width: 20)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .hoverEffect(.highlight)
        // A UIKit pan, not a SwiftUI DragGesture: iOS 26's content-area
        // swipe-back took a rightward drag on the History grip and popped
        // the editor back to the gallery.
        .overlay {
            PanelResizePanRecognizer { translation in
                let start = dragStartWidth ?? shown
                if dragStartWidth == nil { dragStartWidth = start }
                let delta = edge == .leading ? translation : -translation
                width = Double(ResizablePanelWidth.clamped(start + delta, available: availableWidth,
                                                           range: widthRange))
            } onEnded: {
                dragStartWidth = nil
            }
        }
        .accessibilityLabel("Resize panel")
    }
}

/// A transparent view whose pan recognizer reports horizontal translation.
private struct PanelResizePanRecognizer: UIViewRepresentable {
    let onChanged: (CGFloat) -> Void
    let onEnded: () -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.addGestureRecognizer(UIPanGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.pan(_:))))
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject {
        var parent: PanelResizePanRecognizer
        init(parent: PanelResizePanRecognizer) { self.parent = parent }

        @objc func pan(_ recognizer: UIPanGestureRecognizer) {
            switch recognizer.state {
            case .began, .changed:
                // Window coordinates: the grip moves with the panel's edge.
                parent.onChanged(recognizer.translation(in: recognizer.view?.window).x)
            default:
                parent.onEnded()
            }
        }
    }
}

/// Width rule for `ResizableSidePanel`, kept non-generic so tests and the
/// editor's layout can call it.
enum ResizablePanelWidth {
    /// History and Items: the base (290) to twice that.
    static var defaultRange: ClosedRange<CGFloat> {
        ResizableSidePanel<EmptyView>.minWidth...ResizableSidePanel<EmptyView>.maxWidth
    }

    /// `width` held within `range`, and never wider than the viewport less a
    /// margin; an unmeasured (0) viewport gives the range's lower bound.
    static func clamped(_ width: CGFloat, available: CGFloat,
                        range: ClosedRange<CGFloat> = defaultRange) -> CGFloat {
        let minWidth = range.lowerBound
        let upper = max(minWidth, min(range.upperBound,
                                      available - ResizableSidePanel<EmptyView>.margin))
        guard width.isFinite else { return minWidth }
        return min(max(width, minWidth), upper)
    }
}
