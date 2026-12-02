//
//  BlendDragStepTests.swift
//  openshape3dTests
//
//  A fillet or chamfer arrow steps with the grid, but in tenths of a
//  millimetre once the grid is down to 0.5 mm.
//

import XCTest
@testable import openshape3d

final class BlendDragStepTests: XCTestCase {

    func testBlendStepFollowsTheGridAboveHalfAMillimetre() {
        XCTAssertEqual(EditorViewModel.blendDragStep(gridSpacing: 10), 10)
        XCTAssertEqual(EditorViewModel.blendDragStep(gridSpacing: 1), 1)
    }

    func testBlendStepIsATenthOnAHalfMillimetreGridOrFiner() {
        XCTAssertEqual(EditorViewModel.blendDragStep(gridSpacing: 0.5), 0.1)
        XCTAssertEqual(EditorViewModel.blendDragStep(gridSpacing: 0.1), 0.1)
    }

    func testATenthStepLandsOnTenths() {
        let step = EditorViewModel.blendDragStep(gridSpacing: 0.5)
        XCTAssertEqual(GridScale.snap(0.37, step: step), 0.4)
        XCTAssertEqual(GridScale.snap(0.62, step: step), 0.6)
    }
}
