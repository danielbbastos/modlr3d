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
