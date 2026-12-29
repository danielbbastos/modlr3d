//
//  ToolOptionsWindow.swift
//  modlr3d
//
//  The tool options in a floating window. It opens beside the options button
//  (`ToolOptionsButton`) and then stays where it is, whatever the button and
//  the arrow do; its header drags it anywhere over the viewport, and it opens
//  there again for as long as the design is open. A long tool scrolls in it;
//  its bottom edge drags it taller or shorter. It closes with its x, the
//  button, or the tool. Taps outside it reach the model.
//

import SwiftUI

/// Where the window goes. Values in, values out.
nonisolated enum ToolOptionsWindowLayout {
    /// Room for a row's title beside its widest control on one line.
    static let width: CGFloat = 380
    static let margin: CGFloat = 8

    /// Narrower where the area is (a phone held upright).
    static func width(in area: CGSize) -> CGFloat { max(0, min(width, area.width - 2 * margin)) }

    static let headerHeight: CGFloat = 50
    /// The strip under the content that resizes the window.
    static let gripHeight: CGFloat = 18
    /// The least content it can be dragged to.
    static let minContent: CGFloat = 120
    /// How much of the area's height it opens to at most, and never less than
    /// `smallestCap` where that is too little to work in.
    static let openShare: CGFloat = 0.6
    static let smallestCap: CGFloat = 280

    /// The height the content gets, scrolling what is left over. `chosen` is
    /// the height it was dragged to.
    static func contentHeight(of content: CGFloat, area: CGSize, chosen: CGFloat?) -> CGFloat {
        let room = area.height - 2 * margin
        let chrome = headerHeight + gripHeight
        let most = max(80, room - chrome)
        return min(content, cap(area: area, chosen: chosen), most)
    }

    private static func cap(area: CGSize, chosen: CGFloat?) -> CGFloat {
        chosen.map { max(minContent, $0) }
            ?? max((area.height - 2 * margin) * openShare, smallestCap) - headerHeight - gripHeight
    }

    /// Whether there is anything to resize: all of a short tool always shows.
    static func canResize(content: CGFloat) -> Bool { content > minContent }

    /// The chosen height after a drag to `wanted`, from the `chosen` it began
    /// with. Every tool keeps it, so a tool shown whole only ever raises it:
    /// its own small height is not a limit asked for on the longer ones.
    static func resized(to wanted: CGFloat, of content: CGFloat, area: CGSize, room: CGFloat,
                        chosen: CGFloat?) -> CGFloat? {
        let height = max(minContent, min(wanted, room))
        return height >= content && height <= cap(area: area, chosen: chosen) ? chosen : height
    }

    /// Between the options button and the window that opens beside it.
    static let gap: CGFloat = 16

    /// The window's top left corner in `area`. `placed` is where the person
    /// dragged it. Without one it goes by `anchor` (the button), away from the
    /// model the button sits on when it can: right of it, else under it or
    /// over it against the right edge, else left. `opensUnder` (the top tool
    /// pill): centred under the anchor. Without an anchor, the top right
    /// corner.
    static func origin(size: CGSize, area: CGSize, anchor: CGRect?, opensUnder: Bool = false,
                       placed: CGPoint?) -> CGPoint {
        if let placed { return clamped(placed, size: size, area: area) }
        guard let anchor else {
            return clamped(CGPoint(x: area.width, y: 0), size: size, area: area)
        }
        if opensUnder {
            return clamped(CGPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + margin), size: size, area: area)
        }
        let right = anchor.maxX + gap, left = anchor.minX - gap - size.width
        let under = anchor.maxY + gap, over = anchor.minY - gap - size.height
        let level = anchor.midY - size.height / 2
        let place = right + size.width + margin <= area.width ? CGPoint(x: right, y: level)
            : under + size.height + margin <= area.height ? CGPoint(x: area.width, y: under)
            : over >= margin ? CGPoint(x: area.width, y: over)
            : CGPoint(x: left, y: level)
        return clamped(place, size: size, area: area)
    }

    /// Whole on screen; the header is what stays when there is no room.
    static func clamped(_ origin: CGPoint, size: CGSize, area: CGSize) -> CGPoint {
        CGPoint(x: max(margin, min(origin.x, area.width - size.width - margin)),
                y: max(margin, min(origin.y, area.height - size.height - margin)))
    }
}

/// True while a number field in the window is being typed into.
struct NumberEntryActiveKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// For a plain `TextField` in the window (the shared number fields report
/// themselves): it writes its value only when Return or leaving it ends the
/// typing, so Return must not reach Apply before that.
private struct ReportsNumberEntry: ViewModifier {
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content.focused($focused).preference(key: NumberEntryActiveKey.self, value: focused)
    }
}

extension View {
    func reportsNumberEntry() -> some View { modifier(ReportsNumberEntry()) }
}

struct ToolOptionsWindow: View {
    @Bindable var viewModel: EditorViewModel

    @GestureState private var drag: CGSize = .zero
    @State private var contentHeight: CGFloat = 0
    /// The content's height, and the chosen one, when a resize began.
    @State private var resizeStart: (height: CGFloat, chosen: CGFloat?)?
    @GestureState private var resizing = false

    private static let space = "ToolOptionsArea"

    var body: some View {
        GeometryReader { proxy in
            if viewModel.showToolOptions, viewModel.toolHasOptions {
                let area = proxy.size
                let height = ToolOptionsWindowLayout.contentHeight(of: contentHeight, area: area,
                                                                   chosen: viewModel.toolOptionsHeight)
                let chrome = ToolOptionsWindowLayout.headerHeight + ToolOptionsWindowLayout.gripHeight
                let size = CGSize(width: ToolOptionsWindowLayout.width(in: area), height: height + chrome)
                let frame = proxy.frame(in: .global)
                let rest = ToolOptionsWindowLayout.origin(
                    size: size, area: area,
                    anchor: viewModel.toolOptionsAnchor?.offsetBy(dx: -frame.minX, dy: -frame.minY),
                    opensUnder: viewModel.toolOptionsOpensUnder,
                    placed: viewModel.toolOptionsPlace)
                let origin = ToolOptionsWindowLayout.clamped(
                    CGPoint(x: rest.x + drag.width, y: rest.y + drag.height), size: size, area: area)
                card(contentHeight: height, resize: { moved in
                    // Its top stays where it is while the bottom follows.
                    let start = resizeStart ?? (height, viewModel.toolOptionsHeight)
                    if resizeStart == nil {
                        resizeStart = start
                        viewModel.toolOptionsPlace = origin
                    }
                    let room = area.height - ToolOptionsWindowLayout.margin - origin.y - chrome
                    viewModel.toolOptionsHeight = ToolOptionsWindowLayout.resized(
                        to: start.height + moved, of: contentHeight, area: area, room: room, chosen: start.chosen)
                })
                    .frame(width: size.width)
                    // Unseen until measured, so it never jumps into place.
                    .opacity(contentHeight > 0 ? 1 : 0)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.space))
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { value in
                            viewModel.toolOptionsPlace = ToolOptionsWindowLayout.clamped(
                                CGPoint(x: rest.x + value.translation.width, y: rest.y + value.translation.height),
                                size: size, area: area)
                        })
                    .offset(x: origin.x, y: origin.y)
                    .transition(.opacity)
            }
        }
        // Measured in the area, which does not move: on the card, each
        // frame's offset would feed back into the next translation.
        .coordinateSpace(name: Self.space)
        .animation(.easeOut(duration: 0.15), value: viewModel.showToolOptions)
    }

    private func card(contentHeight height: CGFloat, resize: @escaping (CGFloat) -> Void) -> some View {
        VStack(spacing: 0) {
            header
            // Always a scroll view: swapping it in only when the content
            // outgrows the area would rebuild the field being typed in when
            // the keyboard comes up.
            ScrollView {
                ToolOptionsForm(viewModel: viewModel)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .scrollDisabled(contentHeight <= height)
            .frame(height: height)
            grip(resize)
        }
        .background(Self.fill, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .stroke(Color.primary.opacity(0.12), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.2), radius: 14, y: 4)
        .onPreferenceChange(NumberEntryActiveKey.self) { active in
            MainActor.assumeIsolated {
                if viewModel.toolOptionsEntryActive != active { viewModel.toolOptionsEntryActive = active }
            }
        }
        .onDisappear { viewModel.toolOptionsEntryActive = false }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ToolOptionsWindow")
    }

    /// The bottom edge: drag it to make the window taller or shorter.
    private func grip(_ resize: @escaping (CGFloat) -> Void) -> some View {
        let canResize = ToolOptionsWindowLayout.canResize(content: contentHeight)
        return Capsule()
            .fill(Color.secondary.opacity(0.5))
            .frame(width: 36, height: 4)
            .opacity(canResize ? 1 : 0)
            .frame(maxWidth: .infinity)
            .frame(height: ToolOptionsWindowLayout.gripHeight)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.space))
                .updating($resizing) { _, state, _ in state = true }
                .onChanged { resize($0.translation.height) })
            // Also when the drag is cut short, which never reaches onEnded.
            .onChange(of: resizing) { _, now in if !now { resizeStart = nil } }
            .accessibilityElement()
            .accessibilityLabel(L("Height"))
            .accessibilityAdjustableAction { direction in
                resize(direction == .increment ? 60 : -60)
                resizeStart = nil
            }
            .accessibilityIdentifier("ToolOptionsResize")
            .accessibilityHidden(!canResize)
            .allowsHitTesting(canResize)
    }

    private var header: some View {
        HStack {
            Text(ToolPillContent.make(viewModel).title)
                .font(OptionFont.title)
                .lineLimit(1)
                .accessibilityIdentifier("ToolOptionsWindowTitle")
            Spacer()
            Button {
                viewModel.showToolOptions = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 21))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("Close"))
            .accessibilityIdentifier("ToolOptionsClose")
        }
        .padding(.leading, 20)
        .padding(.trailing, 6)
        .frame(height: ToolOptionsWindowLayout.headerHeight)
        .overlay(alignment: .top) {
            Capsule()
                .fill(Color.secondary.opacity(0.5))
                .frame(width: 36, height: 4)
                .padding(.top, 5)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }

    /// Solid, as `MeasurePanel`'s: a material greys out over a light viewport
    /// in dark mode. A shade up from black there, where the fields are black.
    private static let fill = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark ? .secondarySystemBackground : .systemBackground
    })
}
