//
//  DragStepTests.swift
//  openshape3dTests
//
//  Every dragged value — an extrude or push/pull arrow, a fillet or chamfer
//  arrow, the move gizmo, a sketch move — steps with the grid, but in tenths
//  of a millimetre once the grid is down to 0.5 mm (never coarser than the
//  grid itself).
//

import XCTest
@testable import openshape3d

final class DragStepTests: XCTestCase {

    func testDragStepFollowsTheGridAboveHalfAMillimetre() {
        XCTAssertEqual(EditorViewModel.dragStep(gridSpacing: 10), 10)
        XCTAssertEqual(EditorViewModel.dragStep(gridSpacing: 1), 1)
    }

    func testDragStepIsATenthOnAHalfMillimetreGridOrFiner() {
        XCTAssertEqual(EditorViewModel.dragStep(gridSpacing: 0.5), 0.1)
        XCTAssertEqual(EditorViewModel.dragStep(gridSpacing: 0.1), 0.1)
    }

    func testAFinerGridKeepsItsOwnStep() {
        XCTAssertEqual(EditorViewModel.dragStep(gridSpacing: 0.05), 0.05)
        XCTAssertEqual(EditorViewModel.dragStep(gridSpacing: 0.01), 0.01)
    }

    func testATenthStepLandsOnTenths() {
        let step = EditorViewModel.dragStep(gridSpacing: 0.5)
        XCTAssertEqual(GridScale.snap(0.37, step: step), 0.4)
        XCTAssertEqual(GridScale.snap(-2.62, step: step), -2.6)
    }
}
