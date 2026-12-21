import CoreGraphics
import XCTest
@testable import modlr3d

final class HoldSelectTrackerTests: XCTestCase {
    func testSmallWobbleStaysArmed() {
        var tracker = HoldSelectTracker(start: CGPoint(x: 100, y: 100))
        XCTAssertFalse(tracker.move(to: CGPoint(x: 102, y: 103)))
        XCTAssertFalse(tracker.isDragging)
    }

    func testMoveBeyondThresholdStartsMarquee() {
        var tracker = HoldSelectTracker(start: CGPoint(x: 100, y: 100))
        XCTAssertTrue(tracker.move(to: CGPoint(x: 110, y: 100)))
        XCTAssertTrue(tracker.isDragging)
    }

    func testMarqueeStaysOnWhenMovingBackNearStart() {
        var tracker = HoldSelectTracker(start: CGPoint(x: 100, y: 100))
        _ = tracker.move(to: CGPoint(x: 140, y: 130))
        XCTAssertTrue(tracker.move(to: CGPoint(x: 101, y: 100)))
    }
}
