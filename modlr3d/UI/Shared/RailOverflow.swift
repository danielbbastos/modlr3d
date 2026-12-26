import CoreGraphics

/// How many rail rows fit before the rest move into the More column.
enum RailOverflow {
    /// Whole rows that fit, with no slot reserved (never negative).
    static func fitCount(available: CGFloat, rowPitch: CGFloat, fixedHeight: CGFloat) -> Int {
        guard rowPitch > 0 else { return 0 }
        return max(Int(((available - fixedHeight) / rowPitch).rounded(.down)), 0)
    }

    /// Rows to show (More excluded). Returns `total` when every row fits;
    /// otherwise the rows that fit with one slot reserved for More (never negative).
    /// `fixedHeight` is everything that isn't a row (padding, divider).
    static func visibleCount(total: Int, available: CGFloat, rowPitch: CGFloat,
                             fixedHeight: CGFloat) -> Int {
        guard total > 0, rowPitch > 0 else { return max(total, 0) }
        let fit = fitCount(available: available, rowPitch: rowPitch, fixedHeight: fixedHeight)
        if fit >= total { return total }
        return max(fit - 1, 0)
    }
}

/// The constraints rail's split: leading rows stay, the rest move into the
/// More column. More and Settings are pinned below a divider.
enum ConstraintRailLayout {
    /// Rows before the divider that follows Lock.
    static let commonCount = 6
    /// Compact cells so the rail clears the view cube on iPad: a 36×32 cell
    /// with a 22pt glyph, rows `spacing` apart.
    static let cellWidth: CGFloat = 36
    static let cellHeight: CGFloat = 32
    static let glyphSize: CGFloat = 22
    static let spacing: CGFloat = 8
    static let rowPitch: CGFloat = cellHeight + spacing // 40
    /// Rail padding (12) and the divider above the pinned rows (1 + 8).
    private static let chrome: CGFloat = 12 + 9
    /// More and Settings (a cell each) and the spacing around them (3).
    private static let pinned: CGFloat = 2 * cellHeight + 3 * spacing
    /// The middle divider and its spacing (1 + 8 + spacing).
    static let middleDivider: CGFloat = 9 + spacing
    /// Chrome and pinned rows, plus the middle divider held back so it can
    /// never push the rail over.
    static let fixedHeight: CGFloat = chrome + pinned + middleDivider

    struct Split: Equatable {
        var visible: Int
        var showsMiddleDivider: Bool
    }

    /// The rail's top inset: below the toolbar chrome (72) on the leading
    /// side; on the trailing side, below the view cube (rendered at
    /// `OrientationCube.rect`, top-trailing) plus a small gap, so rows
    /// overflow into More instead of overlapping the cube.
    static func topInset(onTrailingSide: Bool) -> CGFloat {
        onTrailingSide ? OrientationCube.topInset + OrientationCube.sizePoints + 8 : 72
    }

    /// `available` <= 0 means unknown: every row shows.
    static func split(rowCount: Int, available: CGFloat) -> Split {
        let visible = available > 0
            ? min(RailOverflow.fitCount(available: available, rowPitch: rowPitch,
                                        fixedHeight: fixedHeight), rowCount)
            : rowCount
        return Split(visible: visible, showsMiddleDivider: visible > commonCount)
    }

    /// The rail's height for `visible` rows (with the middle divider when shown).
    static func railHeight(visible: Int) -> CGFloat {
        CGFloat(visible) * rowPitch + chrome + pinned + (visible > commonCount ? middleDivider : 0)
    }
}

/// The sketch rail's split: Exit and the Sketch button, then a fixed run of
/// draw tools, then More and Construct. Every other tool lives in the More column. While a More
/// tool is active it takes the last draw slot (the displaced tool moves into
/// More in its place) so the armed tool stays visible on the rail.
enum SketchRailLayout {
    /// Rows that are always on the rail besides the draw tools: Exit, the
    /// Sketch button, More and Construct.
    static let pinnedRows = 4

    struct Split: Equatable {
        /// Draw-slot ids shown on the rail, in order.
        var rail: [String]
        /// Ids in the More column, in order.
        var more: [String]
    }

    /// How many draw tools fit. `available` <= 0 means unknown: all of them.
    /// Always at least one, so there is a swap slot.
    static func visibleDrawCount(drawCount: Int, available: CGFloat,
                                 rowPitch: CGFloat, fixedHeight: CGFloat) -> Int {
        guard available > 0, drawCount > 0 else { return max(drawCount, 0) }
        let fit = RailOverflow.fitCount(available: available, rowPitch: rowPitch,
                                        fixedHeight: fixedHeight)
        return min(max(fit - pinnedRows, 1), drawCount)
    }

    /// `active` is the active tool's id, if any. When it sits in the More
    /// column it swaps with the last rail slot.
    static func split(draw: [String], more: [String], visibleDraw: Int, active: String?) -> Split {
        let n = min(max(visibleDraw, 0), draw.count)
        var rail = Array(draw.prefix(n))
        var column = Array(draw.dropFirst(n)) + more
        if let active, let i = column.firstIndex(of: active), let last = rail.last {
            rail[rail.count - 1] = active
            column[i] = last
        }
        return Split(rail: rail, more: column)
    }
}

/// The body-mode rails' split (the main rail and the Modify submenu): rows
/// in priority order stay on the rail while they fit, the rest move into the
/// More column, opened by a More row at the rail's foot. Pinned rows (the
/// Modify submenu's Cancel selection and its divider) are counted in
/// `fixedHeight` and never move. While the active tool would fall into More
/// it takes the last rail slot instead (`SketchRailLayout.split`'s swap).
enum ModifyRailLayout {
    /// Clear space kept above and below the rail inside the region it is
    /// given, so it never runs up against the top bar or the corner clusters.
    static let verticalMargin: CGFloat = 32

    struct Split: Equatable {
        /// Row ids on the rail, in order.
        var rail: [String]
        /// Row ids in the More column, in order. Empty: no More row.
        var more: [String]

        var showsMore: Bool { !more.isEmpty }
    }

    /// `available` <= 0 means unknown: every row shows. `fixedHeight` is
    /// everything that is not a movable row (padding, pinned rows, dividers);
    /// `margin` is held back at both the top and the bottom first. With
    /// overflow one slot goes to More, and at least one tool row always stays.
    static func split(rows: [String], available: CGFloat, active: String?,
                      rowPitch: CGFloat, fixedHeight: CGFloat,
                      margin: CGFloat = verticalMargin) -> Split {
        guard available > 0, !rows.isEmpty else { return Split(rail: rows, more: []) }
        let usable = available - 2 * margin
        let fit = RailOverflow.fitCount(available: usable, rowPitch: rowPitch, fixedHeight: fixedHeight)
        // A single row never moves: More in its place would leave no tool.
        if fit >= rows.count || rows.count == 1 { return Split(rail: rows, more: []) }
        let visible = min(max(fit - 1, 1), rows.count - 1)
        var rail = Array(rows.prefix(visible))
        var more = Array(rows.dropFirst(visible))
        if let active, let i = more.firstIndex(of: active), let last = rail.last {
            rail[rail.count - 1] = active
            more[i] = last
        }
        return Split(rail: rail, more: more)
    }

    /// The rail's height for a split (More row included when shown).
    static func railHeight(_ split: Split, rowPitch: CGFloat, fixedHeight: CGFloat) -> CGFloat {
        CGFloat(split.rail.count + (split.showsMore ? 1 : 0)) * rowPitch + fixedHeight
    }
}

/// Reference ▸ Plane / Axis: whether the constructions of the tapped one fit
/// under the two in the Reference column. When they do not, Plane and Axis
/// take the main rail's place and the constructions stand beside them.
enum ReferenceMenuLayout {
    /// The longer of the two lists decides for both, so Plane and Axis always
    /// open the same way in a given window.
    static let longestList = max(PlaneConstruction.allCases.count, AxisConstruction.allCases.count)

    /// `row` is Reference's place among the main rail's `count` rows; the
    /// rail is centred in `available` (<= 0 means unknown: it fits). Its
    /// dividers all come before Reference.
    static func fitsBelow(row: Int, of count: Int, available: CGFloat,
                          rowPitch: CGFloat, railDividers: Int, dividerPitch: CGFloat) -> Bool {
        guard available > 0 else { return true }
        let dividers = CGFloat(railDividers) * dividerPitch
        // n rows, the spacing between them and the padding: n pitches + 2.
        let rail = CGFloat(count) * rowPitch + 2 + dividers
        // Plane, Axis, the divider and the constructions, level with Reference.
        let column = CGFloat(longestList + 2) * rowPitch + 2 + dividerPitch
        let top = max((available - rail) / 2, 0) + CGFloat(row) * rowPitch + dividers
        return top + column <= available
    }

    /// The constructions listed beside Plane and Axis, and those behind More.
    static func split(rows: [String], available: CGFloat, active: String?,
                      rowPitch: CGFloat) -> ModifyRailLayout.Split {
        ModifyRailLayout.split(rows: rows, available: available, active: active,
                               rowPitch: rowPitch, fixedHeight: 2, margin: 0)
    }
}
