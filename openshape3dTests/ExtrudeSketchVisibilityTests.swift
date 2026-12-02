//
//  ExtrudeSketchVisibilityTests.swift
//  openshape3dTests
//
//  An extrude hides its sketch only when it used the whole sketch; any
//  region left over keeps the sketch on screen.
//

import XCTest
import simd
@testable import openshape3d

final class ExtrudeSketchVisibilityTests: XCTestCase {

    func testSingleRegionSketchIsFullyUsed() throws {
        let sketch = Sketch(plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(10, 10))])
        let profile = try XCTUnwrap(ProfileDetector.detectProfiles(in: sketch).first)
        XCTAssertFalse(EditorViewModel.sketchHasRegionsBeyond(profile, in: sketch))
    }

    func testOtherRegionKeepsTheSketch() throws {
        let sketch = Sketch(plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(10, 10)),
            .rect(id: UUID(), min: SIMD2(20, 0), max: SIMD2(30, 10))])
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        XCTAssertEqual(profiles.count, 2)
        XCTAssertTrue(EditorViewModel.sketchHasRegionsBeyond(profiles[0], in: sketch))
    }

    func testOverlappingRectanglesLeaveRegionsBehind() throws {
        let sketch = Sketch(plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(10, 10)),
            .rect(id: UUID(), min: SIMD2(5, 5), max: SIMD2(15, 15))])
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        let overlap = try XCTUnwrap(profiles.first { $0.contains(SIMD2(7.5, 7.5)) && abs($0.area) < 50 })
        XCTAssertTrue(EditorViewModel.sketchHasRegionsBeyond(overlap, in: sketch),
                      "extruding the overlap leaves the two outer regions")
    }

    /// Extruding the regions one at a time: the sketch hides with the last.
    func testEarlierFeaturesCountAsUsed() throws {
        let sketch = Sketch(plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(10, 10)),
            .rect(id: UUID(), min: SIMD2(20, 0), max: SIMD2(30, 10))])
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        let first = try XCTUnwrap(profiles.first { $0.contains(SIMD2(5, 5)) })
        let second = try XCTUnwrap(profiles.first { $0.contains(SIMD2(25, 5)) })
        XCTAssertTrue(EditorViewModel.sketchHasRegionsBeyond([(second, [])], earlierSeeds: [], in: sketch))
        XCTAssertFalse(EditorViewModel.sketchHasRegionsBeyond(
            [(second, [])], earlierSeeds: [first.interiorPoint], in: sketch),
            "the first region was extruded earlier, so the second uses up the sketch")
    }

    /// Extruding the outer ring of concentric circles: the circles inside
    /// its hole were not used, so the sketch stays visible (for a helix or
    /// another extrude next).
    func testRegionsInsideTheRingsHoleKeepTheSketch() throws {
        let sketch = Sketch(plane: .ground, entities: [
            .circle(id: UUID(), center: .zero, radius: 30),
            .circle(id: UUID(), center: .zero, radius: 20),
            .circle(id: UUID(), center: .zero, radius: 10)])
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        let outer = try XCTUnwrap(profiles.max { abs($0.area) < abs($1.area) })
        XCTAssertTrue(EditorViewModel.sketchHasRegionsBeyond(outer, in: sketch))
    }
}
