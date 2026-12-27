//
//  ToolOptionsWindowTests.swift
//  modlr3dTests
//
//  Where the floating options window goes.
//

import XCTest
@testable import modlr3d

final class ToolOptionsWindowTests: XCTestCase {
    private let area = CGSize(width: 1180, height: 760)
    private let size = CGSize(width: 300, height: 400)

    private func origin(anchor: CGRect? = nil, placed: CGPoint? = nil, area: CGSize? = nil) -> CGPoint {
        ToolOptionsWindowLayout.origin(size: size, area: area ?? self.area, anchor: anchor, placed: placed)
    }

    func testOpensBesideTheButton() {
        let button = CGRect(x: 500, y: 366, width: 28, height: 28)
        XCTAssertEqual(origin(anchor: button), CGPoint(x: 544, y: 180))
        let far = CGRect(x: 1000, y: 366, width: 28, height: 28)
        XCTAssertEqual(origin(anchor: far).x, 1000 - 16 - 300, "no room right, under or over: on the left")
        let high = CGRect(x: 1000, y: 200, width: 28, height: 28)
        XCTAssertEqual(origin(anchor: high), CGPoint(x: 1180 - 300 - 8, y: 244), "under it, against the edge")
        let low = CGRect(x: 1000, y: 600, width: 28, height: 28)
        XCTAssertEqual(origin(anchor: low), CGPoint(x: 1180 - 300 - 8, y: 600 - 16 - 400), "over it")
    }

    func testOpensUnderTheTopPill() {
        let pill = CGRect(x: 400, y: -20, width: 380, height: 90)
        XCTAssertEqual(ToolOptionsWindowLayout.origin(size: size, area: area, anchor: pill, opensUnder: true, placed: nil),
                       CGPoint(x: 590 - 150, y: 78))
    }

    func testStaysOnScreen() {
        XCTAssertEqual(origin(anchor: CGRect(x: 500, y: 4, width: 28, height: 28)).y, 8)
        XCTAssertEqual(origin(anchor: CGRect(x: 500, y: 740, width: 28, height: 28)).y, 760 - 400 - 8)
        XCTAssertEqual(origin(placed: CGPoint(x: 5000, y: -90)), CGPoint(x: 1180 - 300 - 8, y: 8))
        XCTAssertEqual(origin(placed: CGPoint(x: 100, y: 100), area: CGSize(width: 280, height: 300)),
                       CGPoint(x: 8, y: 8), "too small: the header stays")
    }

    func testTheDraggedPlaceWinsOverTheButton() {
        XCTAssertEqual(origin(anchor: CGRect(x: 500, y: 366, width: 28, height: 28), placed: CGPoint(x: 40, y: 50)),
                       CGPoint(x: 40, y: 50))
    }

    func testWithNeitherItIsInTheCorner() {
        XCTAssertEqual(origin(), CGPoint(x: 1180 - 300 - 8, y: 8))
    }

    func testALongToolOpensAtAShareOfTheHeightAndScrolls() {
        func height(_ content: CGFloat, _ area: CGSize, chosen: CGFloat? = nil) -> CGFloat {
            ToolOptionsWindowLayout.contentHeight(of: content, area: area, chosen: chosen)
        }
        let chrome = ToolOptionsWindowLayout.headerHeight + ToolOptionsWindowLayout.gripHeight
        XCTAssertEqual(height(200, area), 200, "a short tool shows whole")
        XCTAssertEqual(height(900, area), (760 - 16) * 0.6 - chrome, accuracy: 0.01)
        XCTAssertEqual(height(900, area, chosen: 600), 600, "dragged taller")
        XCTAssertEqual(height(900, area, chosen: 5000), 760 - 16 - chrome, "never past the area")
        XCTAssertEqual(height(900, area, chosen: 10), ToolOptionsWindowLayout.minContent)
        XCTAssertEqual(height(200, area, chosen: 600), 200, "never taller than the tool needs")
        let low = CGSize(width: 800, height: 340)
        XCTAssertEqual(height(900, low), ToolOptionsWindowLayout.smallestCap - chrome, "room to work in on a low screen")
        XCTAssertEqual(height(900, CGSize(width: 800, height: 200)), 200 - 16 - chrome)
    }

    func testNarrowsToAPhone() {
        XCTAssertEqual(ToolOptionsWindowLayout.width(in: area), 380)
        XCTAssertEqual(ToolOptionsWindowLayout.width(in: CGSize(width: 375, height: 700)), 359)
    }

    func testPicksWrapOntoANewLine() {
        let pill = CGSize(width: 60, height: 28)
        let arranged = FlowLayout.arrange(Array(repeating: pill, count: 5), width: 200, spacing: 6)
        XCTAssertEqual(arranged.origins.map(\.x), [0, 66, 132, 0, 66])
        XCTAssertEqual(arranged.origins.map(\.y), [0, 0, 0, 34, 34])
        XCTAssertEqual(arranged.size, CGSize(width: 192, height: 62))
    }

    func testALongListOfPicksFolds() {
        XCTAssertEqual(OptionChipList.shownCount(of: 10, showsAll: false), 10)
        XCTAssertEqual(OptionChipList.shownCount(of: 11, showsAll: false), 8)
        XCTAssertEqual(OptionChipList.shownCount(of: 11, showsAll: true), 11)
    }
}
