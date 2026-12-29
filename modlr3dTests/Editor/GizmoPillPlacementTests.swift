//
//  GizmoPillPlacementTests.swift
//  modlr3dTests
//

import XCTest
@testable import modlr3d

final class GizmoPillPlacementTests: XCTestCase {
    /// Whichever way the arrow points, the pills' box keeps the gap to it.
    func testPillsClearTheArrowInEveryDirection() {
        let anchor = CGPoint(x: 300, y: 200)
        for size in [CGSize(width: 50, height: 32), CGSize(width: 200, height: 32)] {
            for degrees in stride(from: 0.0, to: 360, by: 15) {
                let r = degrees * .pi / 180
                let c = GizmoPillPlacement.centre(
                    size: size, anchor: anchor, direction: CGVector(dx: cos(r), dy: sin(r)), gap: 26)
                let clearX = abs(c.x - anchor.x) - size.width / 2
                let clearY = abs(c.y - anchor.y) - size.height / 2
                XCTAssertEqual(max(clearX, clearY), 26, accuracy: 1e-6, "\(degrees)")
            }
        }
    }

    func testEndOnArrowPutsPillsAbove() {
        let c = GizmoPillPlacement.centre(size: CGSize(width: 50, height: 32), anchor: .zero, direction: .zero, gap: 26)
        XCTAssertEqual(c, CGPoint(x: 0, y: -42))
    }
}
