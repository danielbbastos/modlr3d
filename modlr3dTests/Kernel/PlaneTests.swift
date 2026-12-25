//
//  PlaneTests.swift
//  modlr3dTests
//
//  Sketch planes (A1): world planes, geometric plane matching, plane picker
//  hit-testing, and the offset construction plane model/command.
//

import XCTest
import simd
@testable import modlr3d

@MainActor
final class PlaneTests: XCTestCase {

    // MARK: - World planes

    func testWorldPlaneNormals() {
        XCTAssertEqual(SketchPlane.ground.normal, SIMD3(0, 1, 0))
        XCTAssertEqual(SketchPlane.worldXY.normal, SIMD3(0, 0, 1))
        XCTAssertEqual(SketchPlane.worldYZ.normal, SIMD3(1, 0, 0))
    }

    // MARK: - Plane coincidence (find-or-create rule)

    func testCoincidenceIgnoresBasisAndInPlaneOrigin() {
        // Same geometric plane, different basis orientation and origin.
        let rotated = SketchPlane(
            origin: SIMD3(3, 0, -2),
            xAxis: simd_normalize(SIMD3(1, 0, -1)),
            yAxis: simd_normalize(SIMD3(-1, 0, -1))
        )
        XCTAssertTrue(SketchPlane.ground.isCoincident(with: rotated))
        // Opposite-facing normal is still the same geometric plane.
        let flipped = SketchPlane(
            origin: .zero,
            xAxis: SIMD3(0, 0, -1),
            yAxis: SIMD3(1, 0, 0)
        )
        XCTAssertEqual(flipped.normal, SIMD3(0, -1, 0))
        XCTAssertTrue(SketchPlane.ground.isCoincident(with: flipped))
    }

    func testCoincidenceRejectsOffsetAndTiltedPlanes() {
        XCTAssertFalse(SketchPlane.ground.isCoincident(with: .offsetGround(y: 2)))
        XCTAssertFalse(SketchPlane.ground.isCoincident(with: .worldXY))
    }

    // MARK: - Plane picker hit-testing

    func testPickHitsTileWithinBoundsOnly() {
        let tiles = PlanePicking.worldTiles
        // Straight down onto the center of the ground tile: the quadrant
        // nearest the isometric view, so world (1.3, 0, 1.3).
        let hitRay = Ray(origin: SIMD3(1.3, 10, 1.3), direction: SIMD3(0, -1, 0))
        let hit = PlanePicking.pick(ray: hitRay, tiles: tiles)
        XCTAssertNotNil(hit)
        XCTAssertEqual(hit?.tile.plane.normal, SIMD3(0, 1, 0))
        XCTAssertEqual(hit.map(\.distance) ?? 0, 10, accuracy: 1e-4)

        // Down onto the ground but outside every tile rectangle.
        let missRay = Ray(origin: SIMD3(5, 10, 5), direction: SIMD3(0, -1, 0))
        XCTAssertNil(PlanePicking.pick(ray: missRay, tiles: tiles))
    }

    func testPickReturnsNearestTile() {
        // Ray through the XY tile first, then onward to the ground tile.
        let target = SIMD3<Float>(1.3, 1.3, 0) // XY tile center
        let origin = SIMD3<Float>(1.3, 5, 5)
        let ray = Ray(origin: origin, direction: simd_normalize(target - origin))
        let hit = PlanePicking.pick(ray: ray, tiles: PlanePicking.worldTiles)
        XCTAssertEqual(hit?.tile.plane.normal, SIMD3(0, 0, 1))
    }

    /// The tiles are the bottom and the two back faces of a cube standing on
    /// the origin with an edge toward the eye, from whichever side that is.
    func testOriginTilesFaceTheEyeFromEverySide() {
        for (x, z) in [(1.0, 1.0), (1, -1), (-1, 1), (-1, -1)] {
            let eye = SIMD3(x * 60, 50, z * 80)
            let tiles = PlanePicking.originTiles.map { $0.resolved(gizmoUnit: 1, eye: eye) }
            XCTAssertEqual(tiles.count, 3)
            for tile in tiles {
                let centre = tile.plane.toWorld((tile.localMin + tile.localMax) / 2)
                let n = simd_normalize(tile.plane.normal)
                XCTAssertLessThan(abs(simd_dot(centre, n)), 1e-9, "on its own plane")
                if abs(n.x) < 0.5 { XCTAssertGreaterThan(centre.x * x, 0, "\(n) from \(eye)") }
                if abs(n.y) < 0.5 { XCTAssertGreaterThan(centre.y, 0, "\(n) stands up") }
                if abs(n.z) < 0.5 { XCTAssertGreaterThan(centre.z * z, 0, "\(n) from \(eye)") }
                XCTAssertEqual(tile.reach, PlanePicking.originTileScale(gizmoUnit: 1), accuracy: 1e-9)
                XCTAssertTrue(tile.localMin.x < tile.localMax.x && tile.localMin.y < tile.localMax.y)
            }
        }
    }

    /// Front, Right and Top put the eye on an axis: float noise there must
    /// not flip a tile.
    func testAnEyeOnAnAxisKeepsThePositiveSide() {
        for eye in [SIMD3(-1e-5, 0, 100.0), SIMD3(100, 0, -1e-5), SIMD3(-1e-5, 100, -1e-5)] {
            XCTAssertEqual(PlanePicking.nearCorner(eye: eye), SIMD3(1, 1, 1))
        }
        XCTAssertEqual(PlanePicking.nearCorner(eye: SIMD3(0, 0, -100)), SIMD3(1, 1, -1), "Back")
    }

    // MARK: - Construction plane model

    func testConstructionPlaneCodableRoundTrip() throws {
        let plane = ConstructionPlane(
            plane: SketchPlane(
                origin: SIMD3(0, 2.5, 0),
                xAxis: SIMD3(1, 0, 0),
                yAxis: SIMD3(0, 0, -1)
            ),
            size: 6
        )
        let data = try JSONEncoder().encode(plane)
        let decoded = try JSONDecoder().decode(ConstructionPlane.self, from: data)
        XCTAssertEqual(decoded, plane)
    }

    func testAddConstructionPlaneCommandAppliesAndReverts() {
        var document = DesignDocument()
        let plane = ConstructionPlane(plane: .offsetGround(y: 3), size: 4)
        let command = AddConstructionPlaneCommand(plane: plane)

        command.apply(to: &document)
        XCTAssertEqual(document.planes, [plane])

        command.revert(in: &document)
        XCTAssertTrue(document.planes.isEmpty)
    }
}
