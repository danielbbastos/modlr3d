//
//  HoldSelectTracker.swift
//  modlr3d
//
//  Press-and-hold selection: a touch held still arms a marquee (the editor
//  shows a ring under the Pencil). Moving on from there draws the marquee
//  from where the hold landed; lifting without moving is Select Through
//  (spec §8.3). Kept free of UIKit so the rule is unit-testable.
//

import CoreGraphics

struct HoldSelectTracker: Equatable {
    /// Travel (pt) after the hold armed before the drag counts as a marquee:
    /// a held Pencil tip wobbles a point or two without meaning to drag.
    static let dragThreshold: CGFloat = 4

    /// Where the hold armed; the marquee's first corner.
    let start: CGPoint
    /// The drag has turned into a marquee.
    private(set) var isDragging = false

    init(start: CGPoint) {
        self.start = start
    }

    /// Feed a move; true when this move starts or continues the marquee.
    mutating func move(to point: CGPoint) -> Bool {
        if !isDragging, hypot(point.x - start.x, point.y - start.y) > Self.dragThreshold {
            isDragging = true
        }
        return isDragging
    }
}
