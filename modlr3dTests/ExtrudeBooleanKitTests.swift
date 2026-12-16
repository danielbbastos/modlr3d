//
//  ExtrudeBooleanKitTests.swift
//  modlr3dTests
//
//  `ExtrudeCutKit` on an analytic body without history (an imported part):
//  union and intersect stay exact when they make one solid, and hand back to
//  the mesh path (`declined`) when they would not — a union that only
//  touches or misses the part, an intersect that leaves nothing — so those
//  keep the editor's old behaviour and messages.
//

import XCTest
import simd
import Euclid
@testable import modlr3d

final class ExtrudeBooleanKitTests: XCTestCase {

    /// A 10 mm box, y 0…10, x and z ±5, with no history.
    private func part() throws -> Body {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        return try XCTUnwrap(STEPKit.body(from: box, name: "part", revision: 1))
    }

    /// A 2 × 2 square sketched on the plane y = `y` (normal +Y), centred at
    /// x = `x`, z = 0.
    private func run(_ kind: BooleanKind, sketchAt y: Double, x: Double = 0,
                     distance: Double) throws -> ExtrudeCutKit.Outcome {
        let plane = SketchPlane(origin: SIMD3(0, y, 0), xAxis: SIMD3(1, 0, 0),
                                yAxis: SIMD3(0, 0, -1))
        let square = Profile(loop: [SIMD2(x - 1, -1), SIMD2(x + 1, -1),
                                    SIMD2(x + 1, 1), SIMD2(x - 1, 1)],
                             kind: .polygonal, sourceEntityIDs: [])
        return ExtrudeCutKit.cut(try part(), outer: square, holes: [], extras: [],
                                 plane: plane, distance: distance, symmetric: false,
                                 kind: kind)
    }

    private func volume(_ outcome: ExtrudeCutKit.Outcome) -> Double? {
        guard case let .cut(body) = outcome, let brep = body.brep else { return nil }
        return OCCTKernel.volume(brep)
    }

    func testAUnionStandingOnThePartStaysExact() throws {
        // On the top face, 3 up: 1000 + 2 × 2 × 3.
        let v = try XCTUnwrap(volume(try run(.union, sketchAt: 10, distance: 3)))
        XCTAssertEqual(v, 1012, accuracy: 1e-6)
    }

    func testAUnionOverlappingThePartStaysExact() throws {
        // From y 8 up 5: 2 mm inside, 3 mm out → +12.
        let v = try XCTUnwrap(volume(try run(.union, sketchAt: 8, distance: 5)))
        XCTAssertEqual(v, 1012, accuracy: 1e-6)
    }

    func testAUnionMissingThePartIsLeftToTheMeshPath() throws {
        guard case .declined = try run(.union, sketchAt: 12, distance: 3) else {
            return XCTFail("a separate solid is not one body: the mesh path decides")
        }
    }

    func testAUnionSharingAWholeFaceFusesExactly() throws {
        // A square beside the box (x 5 … 7) from y 0 up 3: the prism's side
        // x = 5 lies on the box's side, so they fuse into one solid, +12.
        let v = try XCTUnwrap(volume(try run(.union, sketchAt: 0, x: 6, distance: 3)))
        XCTAssertEqual(v, 1012, accuracy: 1e-6)
    }

    func testAnIntersectInsideThePartStaysExact() throws {
        // From y 2 up 4, inside the box: what remains is the 2 × 2 × 4 prism.
        let v = try XCTUnwrap(volume(try run(.intersect, sketchAt: 2, distance: 4)))
        XCTAssertEqual(v, 16, accuracy: 1e-6)
    }

    func testAnEmptyIntersectIsLeftToTheMeshPath() throws {
        guard case .declined = try run(.intersect, sketchAt: 12, distance: 3) else {
            return XCTFail("an empty intersect keeps the editor's own message")
        }
    }

    func testACutStillReportsRemovingEverything() throws {
        // A prism larger than the box through all of it.
        let plane = SketchPlane(origin: SIMD3(0, -1, 0), xAxis: SIMD3(1, 0, 0),
                                yAxis: SIMD3(0, 0, -1))
        let big = Profile(loop: [SIMD2(-6, -6), SIMD2(6, -6), SIMD2(6, 6), SIMD2(-6, 6)],
                          kind: .polygonal, sourceEntityIDs: [])
        let outcome = ExtrudeCutKit.cut(try part(), outer: big, holes: [], extras: [],
                                        plane: plane, distance: 12, symmetric: false)
        switch outcome {
        case .failed, .declined: break
        case .cut: XCTFail("cutting the whole part away is not a result")
        }
    }

    /// Extrude ▸ Intersect's commit scan now asks the kernel (off the main
    /// actor) instead of a mesh intersection per body on it. Both agree on
    /// meeting and missing.
    func testIntersectScanAgreesWithTheMeshScan() throws {
        let target = try part()
        let worldTarget = target.euclidMesh().transformed(by: target.transform.euclid)
        let circle = Profile(loop: (0..<96).map { i in
            let a = Double(i) / 96 * 2 * .pi
            return SIMD2(3 * cos(a), 3 * sin(a))
        }, kind: .polygonal, sourceEntityIDs: [])
        // A prism inside the box, and one far beside it.
        for (x, meets) in [(0.0, true), (100.0, false)] {
            let plane = SketchPlane(origin: SIMD3(x, 2, 0), xAxis: SIMD3(1, 0, 0),
                                    yAxis: SIMD3(0, 0, -1))
            let toolMesh = KernelOps.extrude(profile: circle, holes: [], in: plane,
                                             distance: 4, symmetric: false)
            let meshMeets = !worldTarget.intersection(toolMesh).polygons.isEmpty
            let kernel = ExtrudeCutKit.cut(target, outer: circle, holes: [], extras: [],
                                           plane: plane, distance: 4, symmetric: false,
                                           kind: .intersect)
            var kernelMeets = false
            if case let .cut(body) = kernel {
                kernelMeets = true
                XCTAssertNotNil(body.brep, "x = \(x)")
            }
            XCTAssertEqual(meshMeets, meets, "mesh scan, x = \(x)")
            XCTAssertEqual(kernelMeets, meets, "kernel scan, x = \(x)")
        }
    }
}
