import CoreGraphics
import XCTest
@testable import modlr3d

final class CornerLiftTests: XCTestCase {
    // 1366pt-wide iPad: left cluster at x 14...110, right at 1256...1352.
    let left = CGRect(x: 14, y: 1000, width: 96, height: 96)
    let right = CGRect(x: 1256, y: 1000, width: 96, height: 96)

    func test_noBarNeverLifts() {
        XCTAssertFalse(CornerLift.lifts(barFrame: nil, clusterFrame: left, side: .leading))
        XCTAssertFalse(CornerLift.lifts(barFrame: nil, clusterFrame: nil, side: .trailing))
        XCTAssertFalse(CornerLift.lifts(barFrame: CGRect(x: 0, y: 0, width: 1366, height: 0),
                                  clusterFrame: left, side: .leading))
    }

    func test_narrowCentredBarLeavesCornersDown() {
        let bar = CGRect(x: 433, y: 1100, width: 500, height: 56)
        XCTAssertFalse(CornerLift.lifts(barFrame: bar, clusterFrame: left, side: .leading))
        XCTAssertFalse(CornerLift.lifts(barFrame: bar, clusterFrame: right, side: .trailing))
    }

    func test_barReachingIntoClusterLifts() {
        let wide = CGRect(x: 20, y: 1100, width: 1326, height: 56)
        XCTAssertTrue(CornerLift.lifts(barFrame: wide, clusterFrame: left, side: .leading))
        XCTAssertTrue(CornerLift.lifts(barFrame: wide, clusterFrame: right, side: .trailing))
        // Within the 8pt gap counts as reaching in.
        let nearLeft = CGRect(x: 115, y: 1100, width: 200, height: 56)
        XCTAssertTrue(CornerLift.lifts(barFrame: nearLeft, clusterFrame: left, side: .leading))
        XCTAssertFalse(CornerLift.lifts(barFrame: nearLeft, clusterFrame: right, side: .trailing))
    }

    func test_unmeasuredClusterLiftsWhenBarShows() {
        let bar = CGRect(x: 433, y: 1100, width: 500, height: 56)
        XCTAssertTrue(CornerLift.lifts(barFrame: bar, clusterFrame: nil, side: .leading))
        XCTAssertTrue(CornerLift.lifts(barFrame: bar, clusterFrame: nil, side: .trailing))
    }
}
