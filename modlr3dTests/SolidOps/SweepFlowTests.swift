//
//  SweepFlowTests.swift
//  modlr3dTests
//
//  Which sketch entities can be a sweep path, and the polyline a tap is
//  measured against. Chaining them is `SweepDesignTests`'.
//

import XCTest
import simd
@testable import modlr3d

final class SweepFlowTests: XCTestCase {

    // MARK: - sweepPathPolyline

    func testLineAndArcBecomePolylinesClosedEntitiesDoNot() {
        let line = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(3, 4))
        XCTAssertEqual(EditorViewModel.sweepPathPolyline(of: line), [SIMD2(0, 0), SIMD2(3, 4)])

        let arc = SketchEntity.arc(
            id: UUID(), center: .zero, radius: 2, startAngle: 0, endAngle: .pi / 2
        )
        let arcPoints = EditorViewModel.sweepPathPolyline(of: arc)
        XCTAssertNotNil(arcPoints)
        XCTAssertGreaterThanOrEqual(arcPoints!.count, 2)
        XCTAssertEqual(arcPoints!.first!.x, 2, accuracy: 1e-9)
        XCTAssertEqual(arcPoints!.last!.y, 2, accuracy: 1e-9)

        XCTAssertNil(EditorViewModel.sweepPathPolyline(
            of: .circle(id: UUID(), center: .zero, radius: 1)
        ))
        XCTAssertNil(EditorViewModel.sweepPathPolyline(
            of: .rect(id: UUID(), min: .zero, max: SIMD2(1, 1))
        ))
        XCTAssertNil(EditorViewModel.sweepPathPolyline(
            of: .polygon(id: UUID(), center: .zero, radius: 1, sides: 6, rotation: 0)
        ))
    }
}
