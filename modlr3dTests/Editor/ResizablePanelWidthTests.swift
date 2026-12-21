import XCTest
@testable import modlr3d

final class ResizablePanelWidthTests: XCTestCase {
    func testClampsBetweenBaseAndDouble() {
        XCTAssertEqual(ResizablePanelWidth.clamped(100, available: 2000), 290)
        XCTAssertEqual(ResizablePanelWidth.clamped(400, available: 2000), 400)
        XCTAssertEqual(ResizablePanelWidth.clamped(900, available: 2000), 580)
    }

    func testNeverWiderThanViewportLessMargin() {
        XCTAssertEqual(ResizablePanelWidth.clamped(580, available: 600), 480)
    }

    func testNarrowOrUnmeasuredViewportGivesBaseWidth() {
        XCTAssertEqual(ResizablePanelWidth.clamped(500, available: 0), 290)
        XCTAssertEqual(ResizablePanelWidth.clamped(500, available: 300), 290)
        XCTAssertEqual(ResizablePanelWidth.clamped(.infinity, available: 2000), 290)
    }
}
