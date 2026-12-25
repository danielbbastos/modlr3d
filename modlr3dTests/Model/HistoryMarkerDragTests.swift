//
//  HistoryMarkerDragTests.swift
//  modlr3dTests
//
//  Sliding History's "Built to here" bar: which steps it leaves built, how the
//  rows make room for it.
//

import XCTest
@testable import modlr3d

final class HistoryMarkerDragTests: XCTestCase {
    /// Rows 48 high, a 24-high bar, 2 between them: `cut` steps above the bar.
    private func drag(steps: Int = 4, cut: Int, hidden: Set<Int> = []) -> HistoryMarkerDrag {
        var y: CGFloat = 0
        var rows: [HistoryMarkerDrag.Row] = []
        var marker: CGFloat = 0
        for index in 0...steps {
            if index == cut { marker = y; y += 26 }
            guard index < steps, !hidden.contains(index) else { continue }
            rows.append(.init(index: index, minY: y, maxY: y + 48))
            y += 50
        }
        return HistoryMarkerDrag(startCut: cut, stepCount: steps, rows: rows,
                                 markerMinY: marker, markerMaxY: marker + 24, spacing: 2)
    }

    private func moved(_ drag: HistoryMarkerDrag, by travel: CGFloat) -> HistoryMarkerDrag {
        var drag = drag
        drag.travel = travel
        return drag
    }

    func testTheBarPassesARowAtItsMiddle() {
        let start = drag(cut: 4)
        XCTAssertEqual(start.cut, 4)
        // The bar's middle is 38 below the middle of the row above it.
        XCTAssertEqual(moved(start, by: -37).cut, 4)
        XCTAssertEqual(moved(start, by: -39).cut, 3)
        XCTAssertEqual(moved(start, by: -89).cut, 2)
        XCTAssertEqual(moved(start, by: -1000).cut, 0, "above the first step")

        let top = drag(cut: 1)
        XCTAssertEqual(moved(top, by: 37).cut, 1)
        XCTAssertEqual(moved(top, by: 39).cut, 2)
        XCTAssertEqual(moved(top, by: 1000).cut, 4, "past the last step: the latest")
    }

    func testTheListScrollsOnlyWhenTheBarIsDraggedTowardItsEdge() {
        func scroll(_ from: CGFloat, _ to: CGFloat) -> CGFloat {
            HistoryMarkerDrag.autoScroll(from: from, to: to, height: 600)
        }
        XCTAssertEqual(scroll(580, 580), 0, "held where it sits, at the bottom")
        XCTAssertEqual(scroll(20, 22), 0, "held where it sits, at the top")
        XCTAssertEqual(scroll(580, 566), 0, "leaving the bottom")
        XCTAssertEqual(scroll(20, 34), 0, "leaving the top")
        XCTAssertEqual(scroll(580, 590), 1)
        XCTAssertEqual(scroll(300, 570), 1)
        XCTAssertEqual(scroll(20, 10), -1)
        XCTAssertEqual(scroll(300, 30), -1)
        XCTAssertEqual(scroll(300, 400), 0, "away from both")
    }

    func testPassedRowsMakeRoomAndTheOthersStay() {
        let up = moved(drag(cut: 4), by: -89)
        XCTAssertEqual((0..<4).map { up.rowOffset(index: $0) }, [0, 0, 26, 26])
        let down = moved(drag(cut: 1), by: 89)
        XCTAssertEqual((0..<4).map { down.rowOffset(index: $0) }, [0, -26, -26, 0])
        XCTAssertEqual((0..<4).map { drag(cut: 2).rowOffset(index: $0) }, [0, 0, 0, 0])
    }

    func testTheBarStaysInTheListAndSettlesInItsGap() {
        let start = drag(cut: 4)
        XCTAssertEqual(moved(start, by: -30).markerOffset, -30, "under the finger")
        XCTAssertEqual(moved(start, by: 500).markerOffset, 0)
        XCTAssertEqual(moved(start, by: -5000).markerOffset, -200)

        // Where it settles is where the list lays it out for that cut.
        for (from, travel) in [(4, CGFloat(-89)), (4, -5000), (1, 89), (1, 5000), (2, 10)] {
            var drag = moved(self.drag(cut: from), by: travel)
            drag.isSettling = true
            XCTAssertEqual(drag.markerMinY + drag.markerOffset, self.drag(cut: drag.cut).markerMinY,
                           "from \(from) by \(travel)")
        }
    }

    func testFilteredOutStepsStayOnTheirSide() {
        // Steps 0, 2 and 5 are hidden; 1, 3 and 4 are shown.
        let start = drag(steps: 6, cut: 3, hidden: [0, 2, 5])
        XCTAssertEqual(start.cut, 3, "an unmoved bar changes nothing")
        XCTAssertEqual(moved(start, by: 39).cut, 4)
        XCTAssertEqual(moved(start, by: 500).cut, 6)
        XCTAssertEqual(moved(start, by: -500).cut, 1, "the hidden first step stays built")
    }
}
