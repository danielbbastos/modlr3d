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
    static let commonCount = 7
    static let rowPitch: CGFloat = 50
    /// Padding (12), the divider above the pinned rows (9), More and Settings
    /// (40 each) and the spacing around them (30), plus the middle divider's
    /// 19 held back so it can never push the rail over.
    static let fixedHeight: CGFloat = 12 + 9 + 80 + 30 + 19

    struct Split: Equatable {
        var visible: Int
        var showsMiddleDivider: Bool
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
        CGFloat(visible) * rowPitch + 12 + 9 + 80 + 30 + (visible > commonCount ? 19 : 0)
    }
}

/// The sketch rail's split: Exit and Construct, then a fixed run of draw
/// tools, then More. Every other tool lives in the More column. While a More
/// tool is active it takes the last draw slot (the displaced tool moves into
/// More in its place) so the armed tool stays visible on the rail.
enum SketchRailLayout {
    /// Rows that are always on the rail besides the draw tools: Exit, Construct, More.
    static let pinnedRows = 3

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
