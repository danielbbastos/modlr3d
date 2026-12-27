//
//  ToolOptionsRows.swift
//  modlr3d
//
//  The pieces every tool's options are built from (`ToolOptionsForm`,
//  `BodyToolOptionsForm`): titled sections of rows on one rounded
//  background, and the controls that sit at a row's end. Three text sizes:
//  the window's title, a section's title, a row.
//

import SwiftUI

enum OptionFont {
    static let title = Font.title3.weight(.semibold)
    static let section = Font.footnote.weight(.semibold)
    static let row = Font.subheadline
    static let chip = Font.footnote
    /// 12 pt at the default text size.
    static let count = Font.caption
}

// MARK: - Sections and rows

/// A title over its rows. `value` reads at the right end of the title's line,
/// for a section whose control shows no words of its own.
struct OptionSection<Content: View>: View {
    let title: String
    var value: String?
    var valueIdentifier = ""
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if let value {
                    Text(value).accessibilityIdentifier(valueIdentifier)
                }
            }
            .font(OptionFont.section)
            .lineLimit(1)
            .padding(.horizontal, 4)
            content
        }
    }
}

/// Rows on one rounded background, a hairline between them.
struct OptionGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        rows
            .background(Color(uiColor: .secondarySystemFill),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // Group(subviews:) is iOS 18+; the app supports iOS 17, where rows stack without the hairlines.
    @ViewBuilder private var rows: some View {
        if #available(iOS 18.0, *) {
            Group(subviews: content) { subviews in
                VStack(spacing: 0) {
                    ForEach(subviews.indices, id: \.self) { index in
                        if index > 0 { Divider().padding(.leading, 14) }
                        subviews[index]
                    }
                }
            }
        } else {
            VStack(spacing: 0) { content }
        }
    }
}

/// A title on the left, its control on the right.
struct OptionRow<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    init(_ title: String, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
            Spacer(minLength: 8)
            trailing
        }
        .font(OptionFont.row)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
    }
}

// MARK: - Menus

/// What a row's menu shows closed: the choice and the up-down arrows.
struct OptionMenuLabel: View {
    let title: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol) }
            // The longest names shrink a little before they are cut.
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
            Image(systemName: "chevron.up.chevron.down").font(.caption2)
        }
        .font(OptionFont.row)
        .contentShape(Rectangle())
    }
}

/// A row that picks one of a few choices from a menu.
struct OptionPickerRow<Choice: Hashable>: View {
    let title: String
    let identifier: String
    @Binding var selection: Choice
    let choices: [Choice]
    let name: (Choice) -> String

    init(_ title: String, _ identifier: String, selection: Binding<Choice>, choices: [Choice],
         name: @escaping (Choice) -> String) {
        self.title = title
        self.identifier = identifier
        _selection = selection
        self.choices = choices
        self.name = name
    }

    var body: some View {
        OptionRow(title) {
            Menu {
                Picker(title, selection: $selection) {
                    ForEach(choices, id: \.self) { Text(name($0)).tag($0) }
                }
            } label: {
                OptionMenuLabel(title: name(selection))
            }
            .accessibilityLabel(title)
            .accessibilityValue(name(selection))
            .accessibilityIdentifier(identifier)
        }
    }
}

// MARK: - Numbers

/// How a number field is drawn: with the system's border (the bars), as a
/// well in an options row, or bare inside a stepper's well.
enum NumberFieldChrome {
    case bordered, well, bare
    static let height: CGFloat = 32
}

private struct NumberFieldChromeKey: EnvironmentKey {
    static let defaultValue = NumberFieldChrome.bordered
}

extension EnvironmentValues {
    var numberFieldChrome: NumberFieldChrome {
        get { self[NumberFieldChromeKey.self] }
        set { self[NumberFieldChromeKey.self] = newValue }
    }
}

private struct NumberFieldStyling: ViewModifier {
    @Environment(\.numberFieldChrome) private var chrome
    let width: CGFloat

    func body(content: Content) -> some View {
        switch chrome {
        case .bordered:
            content.textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: width)
        case .well:
            content.textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .padding(.horizontal, 10)
                .frame(width: width)
                .frame(minHeight: NumberFieldChrome.height)
                .optionWell()
        case .bare:
            content.textFieldStyle(.plain)
                .multilineTextAlignment(.center)
                .frame(width: width)
                .frame(minHeight: NumberFieldChrome.height)
        }
    }
}

extension View {
    /// A number field's width and border, by where it stands.
    func numberFieldStyle(width: CGFloat) -> some View { modifier(NumberFieldStyling(width: width)) }

    /// The one background of a row's number, alone or with its − and +.
    func optionWell() -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return background(OptionWell.fill, in: shape)
            .overlay(shape.stroke(Color.primary.opacity(0.1), lineWidth: 0.5).allowsHitTesting(false))
    }
}

private enum OptionWell {
    static let fill = Color(uiColor: UIColor {
        $0.userInterfaceStyle == .dark ? .tertiarySystemFill : .systemBackground
    })
}

/// A plain number field with its unit in the same well.
struct OptionUnitWell<Field: View>: View {
    let unit: String
    @ViewBuilder var field: Field

    var body: some View {
        HStack(spacing: 4) {
            field.textFieldStyle(.plain).multilineTextAlignment(.trailing)
            Text(unit).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .frame(width: 110)
        .frame(minHeight: NumberFieldChrome.height)
        .optionWell()
    }
}

/// − number + as one control. Identifiers are `prefix` plus Minus and Plus;
/// the field brings its own.
struct OptionStepper<Field: View>: View {
    let prefix: String
    let decrease: String
    let increase: String
    let step: (_ up: Bool) -> Void
    @ViewBuilder var field: Field

    var body: some View {
        HStack(spacing: 0) {
            button("minus", decrease, prefix + "Minus") { step(false) }
            field.environment(\.numberFieldChrome, .bare)
            button("plus", increase, prefix + "Plus") { step(true) }
        }
        .optionWell()
    }

    private func button(_ symbol: String, _ label: String, _ identifier: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.footnote.weight(.semibold))
                .frame(width: 36)
                .frame(minHeight: NumberFieldChrome.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Picks

/// How many picks a row holds, before the row's button: small grey text and a
/// thin divider. Never a capsule: those are single picks that can be removed
/// (`OptionChip`).
struct OptionCount: View {
    let text: String
    var identifier = ""

    init(_ text: String, identifier: String = "") {
        self.text = text
        self.identifier = identifier
    }

    var body: some View {
        Text(text)
            .font(OptionFont.count)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityIdentifier(identifier)
        Rectangle()
            .fill(Color.secondary.opacity(0.5))
            .frame(width: 1, height: 16)
            .accessibilityHidden(true)
    }
}

/// A capsule naming one pick. It carries an x, and a tap anywhere on it takes
/// the pick back.
struct OptionChip: View {
    let text: String
    let clear: String
    let identifier: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(text)
                Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            .font(OptionFont.chip)
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(minHeight: 28)
            .background(Capsule().fill(Color.secondary.opacity(0.18)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(text)
        .accessibilityHint(clear)
        .accessibilityIdentifier(identifier)
    }
}

/// Picks in order as capsules, each taken back with a tap. A long list shows
/// its first ones and how many more there are.
struct OptionChipList: View {
    let names: [String]
    let clear: String
    let identifier: String
    let remove: (Int) -> Void

    @State private var showsAll = false

    /// At most this many show unfolded; a longer list folds to `folded`.
    nonisolated static let limit = 10
    nonisolated static let folded = 8

    nonisolated static func shownCount(of count: Int, showsAll: Bool) -> Int {
        showsAll || count <= limit ? count : folded
    }

    var body: some View {
        let shown = Self.shownCount(of: names.count, showsAll: showsAll)
        FlowLayout(spacing: 6) {
            ForEach(0..<shown, id: \.self) { index in
                OptionChip(text: names[index], clear: clear, identifier: "\(identifier)-\(index)") { remove(index) }
            }
            if names.count > Self.limit {
                Button(showsAll ? L("Show Less") : L("+\(names.count - shown) more")) { showsAll.toggle() }
                    .font(OptionFont.chip)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 28)
                    .accessibilityIdentifier(identifier + "-More")
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }
}

/// Views left to right, onto a new line when the next one does not fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    /// Each view's corner, and the size of them all.
    nonisolated static func arrange(_ sizes: [CGSize], width: CGFloat, spacing: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = []
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for size in sizes {
            if x > 0, x + size.width > width {
                y += line + spacing
                x = 0
                line = 0
            }
            origins.append(CGPoint(x: x, y: y))
            widest = max(widest, x + size.width)
            x += size.width + spacing
            line = max(line, size.height)
        }
        return (origins, CGSize(width: widest, height: y + line))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let arranged = Self.arrange(subviews.map { $0.sizeThatFits(.unspecified) },
                                    width: proposal.width ?? .infinity, spacing: spacing).size
        return CGSize(width: proposal.width ?? arranged.width, height: arranged.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let origins = Self.arrange(sizes, width: bounds.width, spacing: spacing).origins
        for (view, (origin, size)) in zip(subviews, zip(origins, sizes)) {
            view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                       proposal: ProposedViewSize(size))
        }
    }
}

// MARK: - Result

/// What a solid does with the bodies it meets: five icons, and the picked
/// one's name at the end of the section's title.
struct OptionResultSection: View {
    let selected: BooleanOverride?
    var choices: [BooleanOverride] = BooleanOverride.allCases
    /// Accessibility identifiers are this plus "Name", and "-" plus a choice.
    var identifierPrefix = "ExtrudeResult"
    let pick: (BooleanOverride) -> Void

    var body: some View {
        OptionSection(title: L("Result"), value: selected.map { LKey($0.rawValue) },
                      valueIdentifier: identifierPrefix + "Name") {
            HStack(spacing: 4) {
                ForEach(choices, id: \.self) { kind in
                    button(kind, selected: selected == kind)
                }
            }
            .padding(3)
            .background(Color(uiColor: .secondarySystemFill),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func button(_ kind: BooleanOverride, selected: Bool) -> some View {
        Button {
            pick(kind)
        } label: {
            BooleanResultIcon(kind: kind)
                .frame(maxWidth: .infinity, minHeight: 38)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(selected ? Color.accentColor : Color.clear,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(LKey(kind.rawValue))
        .accessibilityLabel(LKey(kind.rawValue))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(identifierPrefix + "-" + kind.rawValue)
    }
}

/// The Result icons: two overlapping squares, the outline of what is left
/// drawn solid and what goes away dashed.
struct BooleanResultIcon: View {
    let kind: BooleanOverride
    var size: CGFloat = 23

    var body: some View {
        let scale = CGAffineTransform(scaleX: size / 24, y: size / 24)
        ZStack {
            Self.kept(kind).applying(scale)
                .stroke(style: StrokeStyle(lineWidth: (kind == .intersect ? 1.9 : 1.5) * size / 24,
                                           lineCap: .round, lineJoin: .round))
            Self.gone(kind).applying(scale)
                .stroke(style: StrokeStyle(lineWidth: 1.5 * size / 24, lineCap: .round, lineJoin: .round,
                                           dash: [1.6 * size / 24, 2.4 * size / 24]))
                .opacity(0.6)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    // On a 24 × 24 grid.
    private static func kept(_ kind: BooleanOverride) -> Path {
        switch kind {
        case .auto:
            var path = sparkle(center: CGPoint(x: 10.5, y: 13.5), radius: 8)
            path.addPath(sparkle(center: CGPoint(x: 19, y: 5), radius: 3))
            return path
        case .newBody:
            var path = Path(CGRect(x: 4, y: 4, width: 16, height: 16))
            path.addPath(line([(12, 8.5), (12, 15.5)]))
            path.addPath(line([(8.5, 12), (15.5, 12)]))
            return path
        case .union:
            return line([(3, 9), (9, 9), (9, 3), (21, 3), (21, 15), (15, 15), (15, 21), (3, 21)], closed: true)
        case .subtract:
            return line([(3, 9), (9, 9), (9, 15), (15, 15), (15, 21), (3, 21)], closed: true)
        case .intersect:
            return Path(CGRect(x: 9, y: 9, width: 6, height: 6))
        }
    }

    private static func gone(_ kind: BooleanOverride) -> Path {
        let upper = line([(9, 9), (9, 3), (21, 3), (21, 15), (15, 15)])
        switch kind {
        case .auto, .newBody, .union: return Path()
        case .subtract: return upper
        case .intersect:
            var path = upper
            path.addPath(line([(9, 9), (3, 9), (3, 21), (15, 21), (15, 15)]))
            return path
        }
    }

    private static func line(_ points: [(CGFloat, CGFloat)], closed: Bool = false) -> Path {
        var path = Path()
        path.addLines(points.map { CGPoint(x: $0.0, y: $0.1) })
        if closed { path.closeSubpath() }
        return path
    }

    /// A four-pointed star with hollow sides.
    private static func sparkle(center: CGPoint, radius: CGFloat) -> Path {
        let waist = radius * 0.22
        let tips = [(0, -1), (1, 0), (0, 1), (-1, 0)].map { (x: CGFloat, y: CGFloat) in
            CGPoint(x: center.x + x * radius, y: center.y + y * radius)
        }
        let waists = [(1, -1), (1, 1), (-1, 1), (-1, -1)].map { (x: CGFloat, y: CGFloat) in
            CGPoint(x: center.x + x * waist, y: center.y + y * waist)
        }
        var path = Path()
        path.move(to: tips[0])
        for index in 0..<4 { path.addQuadCurve(to: tips[(index + 1) % 4], control: waists[index]) }
        path.closeSubpath()
        return path
    }
}
