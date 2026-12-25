//
//  HistoryMarkerDrag.swift
//  modlr3d
//
//  A drag of History's "Built to here" bar, as numbers: the rows as they were
//  laid out when it began, and how far the bar has moved since. The list
//  itself does not change until the bar lands; until then the bar and the rows
//  it has passed are drawn offset, so the drag never fights the layout.
//

import CoreGraphics

nonisolated struct HistoryMarkerDrag: Equatable {
    /// A shown row (the filter's hidden ones are left out), top to bottom.
    struct Row: Equatable {
        /// The step's position in the whole history.
        var index: Int
        var minY: CGFloat
        var maxY: CGFloat
        var midY: CGFloat { (minY + maxY) / 2 }
    }

    /// The history as the drag found it. A change under the finger (an undo)
    /// makes the drag stale.
    let startCut: Int
    let stepCount: Int
    let rows: [Row]
    let markerMinY: CGFloat
    let markerMaxY: CGFloat
    /// The list's gap between rows.
    let spacing: CGFloat
    /// How far the finger has moved the bar.
    var travel: CGFloat = 0
    /// Let go: the bar goes to its place and waits there for the rebuild.
    var isSettling = false

    /// How many shown rows were above the bar at the start.
    var startSlot: Int { rows.filter { $0.index < startCut }.count }

    /// How many shown rows are above the bar now. A row is passed when the
    /// bar's middle crosses the middle of where the row began, both ways, so a
    /// row that has just made room does not jump back.
    var slot: Int {
        let middle = (markerMinY + markerMaxY) / 2 + travel
        return rows.filter { $0.midY < middle }.count
    }

    /// The rollback marker for `slot`. Hidden steps next to an unmoved bar
    /// stay as they were; past the last shown row is the latest.
    var cut: Int {
        let slot = slot
        if slot == startSlot { return startCut }
        if slot == rows.count { return stepCount }
        return slot == 0 ? rows[0].index : rows[slot - 1].index + 1
    }

    /// Where the bar is drawn: under the finger, inside the list, then in the
    /// gap the rows left.
    var markerOffset: CGFloat {
        guard let first = rows.first, let last = rows.last else { return 0 }
        guard isSettling else {
            return min(max(travel, min(first.minY - markerMinY, 0)), max(last.maxY - markerMaxY, 0))
        }
        let slot = slot
        if slot < startSlot { return rows[slot].minY - markerMinY }
        if slot > startSlot { return rows[slot - 1].maxY - markerMaxY }
        return 0
    }

    /// Whether a bar held at an edge of the list scrolls it: -1 up, 1 down,
    /// 0 not. Only once the finger has moved toward that edge, so a bar that
    /// sits there can be touched without the list running under it. Both
    /// positions are in the list's visible part.
    static func autoScroll(from startY: CGFloat, to fingerY: CGFloat, height: CGFloat) -> CGFloat {
        let edge = min(40, height / 4), slack: CGFloat = 4
        if fingerY < edge, fingerY < startY - slack { return -1 }
        if fingerY > height - edge, fingerY > startY + slack { return 1 }
        return 0
    }

    /// The room a row makes: the rows the bar has passed move one bar's
    /// height the other way.
    func rowOffset(index: Int) -> CGFloat {
        let room = markerMaxY - markerMinY + spacing
        if index < startCut, index >= cut { return room }
        if index >= startCut, index < cut { return -room }
        return 0
    }
}
