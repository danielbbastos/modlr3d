//
//  PatternTextTests.swift
//  modlr3dTests
//
//  Pattern math (spec §1.11 / §5.7) and text-to-sketch (spec §1.12).
//

import XCTest
import simd
@testable import modlr3d

final class PatternTextTests: XCTestCase {

    // MARK: - Linear pattern (3D)

    func testLinearPatternCountAndPositions() {
        let transforms = PatternKit.linearTransforms(
            direction: SIMD3(1, 0, 0), spacing: 2, count: 4
        )
        XCTAssertEqual(transforms.count, 4)
        XCTAssertEqual(transforms[0].translation, .zero, "First instance is the original")
        XCTAssertEqual(transforms[0].rotation.angle, 0, accuracy: 1e-12)
        for i in 0..<4 {
            XCTAssertEqual(transforms[i].translation.x, Double(i) * 2, accuracy: 1e-12)
            XCTAssertEqual(transforms[i].translation.y, 0, accuracy: 1e-12)
            XCTAssertEqual(transforms[i].translation.z, 0, accuracy: 1e-12)
        }
    }

    func testLinearPatternNormalizesDirection() {
        // Non-unit direction: spacing is still the center-to-center distance.
        let transforms = PatternKit.linearTransforms(
            direction: SIMD3(0, 5, 0), spacing: 3, count: 2
        )
        XCTAssertEqual(transforms.count, 2)
        XCTAssertEqual(transforms[1].translation.y, 3, accuracy: 1e-12)
    }

    func testTwoAxisGridCountAndPositions() {
        let transforms = PatternKit.linearTransforms(
            direction: SIMD3(1, 0, 0), spacing: 2, count: 3,
            secondDirection: SIMD3(0, 0, 1), secondSpacing: 5, secondCount: 2
        )
        XCTAssertEqual(transforms.count, 6, "3 × 2 grid")
        XCTAssertEqual(transforms[0].translation, .zero)

        // Every grid slot present exactly once.
        var expected = Set<String>()
        for j in 0..<2 {
            for i in 0..<3 {
                expected.insert("\(i * 2),0,\(j * 5)")
            }
        }
        let actual = Set(transforms.map { t in
            "\(Int(t.translation.x.rounded())),\(Int(t.translation.y.rounded())),\(Int(t.translation.z.rounded()))"
        })
        XCTAssertEqual(actual, expected)
    }

    func testThreeAxisGridCount() {
        let transforms = PatternKit.linearTransforms(
            direction: SIMD3(1, 0, 0), spacing: 1, count: 2,
            secondDirection: SIMD3(0, 1, 0), secondSpacing: 1, secondCount: 3,
            thirdDirection: SIMD3(0, 0, 1), thirdSpacing: 1, thirdCount: 4
        )
        XCTAssertEqual(transforms.count, 24)
        XCTAssertEqual(
            transforms.last!.translation, SIMD3(1, 2, 3),
            "Far corner of the 2×3×4 grid"
        )
    }

    // MARK: - Circular pattern (3D)

    func testCircularFullTurnPositionsOnCircle() {
        let center = SIMD3<Double>(0, 0, 0)
        let seed = SIMD3<Double>(1, 0, 0)
        let transforms = PatternKit.circularTransforms(
            center: center, axis: SIMD3(0, 1, 0), count: 6,
            totalAngle: 2 * .pi, rotateInstances: true
        )
        XCTAssertEqual(transforms.count, 6)
        XCTAssertEqual(transforms[0].translation, .zero, "First instance is the original")

        // Full turn / 6: instances every 60°, each landing on the unit circle.
        for (i, t) in transforms.enumerated() {
            let p = t.applying(to: seed)
            XCTAssertEqual(simd_length(p - center), 1, accuracy: 1e-9)
            XCTAssertEqual(p.y, 0, accuracy: 1e-9, "Stays in the plane normal to the axis")
            let angle = atan2(-p.z, p.x) // +Y axis rotation carries +X toward -Z
            let expected = Double(i) * .pi / 3
            let wrapped = (angle - expected).truncatingRemainder(dividingBy: 2 * .pi)
            XCTAssertEqual(
                min(abs(wrapped), 2 * .pi - abs(wrapped)), 0, accuracy: 1e-9,
                "Instance \(i) at \(expected) rad"
            )
        }
    }

    func testCircularRotatedInstanceRotationValues() {
        let transforms = PatternKit.circularTransforms(
            center: SIMD3(2, 0, 0), axis: SIMD3(0, 1, 0), count: 6,
            totalAngle: 2 * .pi, rotateInstances: true
        )
        for (i, t) in transforms.enumerated() {
            XCTAssertEqual(
                t.rotation.angle, Double(i) * .pi / 3, accuracy: 1e-9,
                "Rotated orientation spins with the pattern"
            )
        }
    }

    func testCircularUniformKeepsOrientation() {
        let center = SIMD3<Double>(0, 0, 0)
        let seed = SIMD3<Double>(1, 0, 0)
        let transforms = PatternKit.circularTransforms(
            center: center, axis: SIMD3(0, 1, 0), count: 4,
            totalAngle: 2 * .pi, rotateInstances: false, referencePoint: seed
        )
        for t in transforms {
            XCTAssertEqual(t.rotation.angle, 0, accuracy: 1e-12, "Uniform keeps orientation")
            let p = t.applying(to: seed)
            XCTAssertEqual(simd_length(p - center), 1, accuracy: 1e-9)
        }
    }

    func testCircularPartialAngleSpreadsFirstToLast() {
        // 90° over 3 instances: first→last is the total angle (45° spacing).
        let transforms = PatternKit.circularTransforms(
            center: .zero, axis: SIMD3(0, 0, 1), count: 3,
            totalAngle: .pi / 2, rotateInstances: true
        )
        XCTAssertEqual(transforms[1].rotation.angle, .pi / 4, accuracy: 1e-9)
        XCTAssertEqual(transforms[2].rotation.angle, .pi / 2, accuracy: 1e-9)
    }

    // MARK: - Sketch-space patterns

    func testLinearSketchTransforms() {
        let transforms = PatternKit.linearSketchTransforms(
            direction: SIMD2(0, 1), spacing: 4, count: 3
        )
        XCTAssertEqual(transforms.count, 3)
        XCTAssertEqual(transforms[0], .identity)
        XCTAssertEqual(transforms[2].apply(SIMD2(1, 1)), SIMD2(1, 9))
    }

    func testCircularSketchRotationOfRectEntity() {
        // Rotate a rect 90° CCW about the origin: it can't stay an
        // axis-aligned rect, so it explodes into four lines.
        let rect = SketchEntity.rect(id: UUID(), min: SIMD2(1, 0), max: SIMD2(2, 1))
        let transforms = PatternKit.circularSketchTransforms(
            center: .zero, count: 4, totalAngle: 2 * .pi, rotateInstances: true
        )
        XCTAssertEqual(transforms.count, 4)

        let copy = PatternKit.transformed(rect, by: transforms[1])
        XCTAssertEqual(copy.count, 4, "Rotated rect becomes four lines")

        // (1,0)→(0,1), (2,1)→(-1,2): collect all endpoints and check corners.
        var endpoints: [SIMD2<Double>] = []
        for entity in copy {
            guard case let .line(_, a, b) = entity else {
                return XCTFail("Expected line entities")
            }
            endpoints.append(a)
            endpoints.append(b)
        }
        let expectedCorners: [SIMD2<Double>] = [
            SIMD2(0, 1), SIMD2(0, 2), SIMD2(-1, 2), SIMD2(-1, 1),
        ]
        for corner in expectedCorners {
            XCTAssertTrue(
                endpoints.contains { simd_length($0 - corner) < 1e-9 },
                "Missing rotated corner \(corner)"
            )
        }

        // Identity instance keeps the rect an axis-aligned rect.
        let original = PatternKit.transformed(rect, by: transforms[0])
        XCTAssertEqual(original.count, 1)
        guard case .rect = original[0] else {
            return XCTFail("Identity transform should keep the rect entity")
        }
    }

    func testSketchRotationCarriesEntityRotationFields() {
        var t = SketchPatternTransform.identity
        t.rotation = .pi / 2

        let polygon = SketchEntity.polygon(
            id: UUID(), center: SIMD2(1, 0), radius: 2, sides: 6, rotation: 0.1
        )
        guard case let .polygon(_, center, radius, sides, rotation) =
                PatternKit.transformed(polygon, by: t)[0] else {
            return XCTFail("Polygon should stay a polygon")
        }
        XCTAssertEqual(sides, 6)
        XCTAssertEqual(radius, 2, accuracy: 1e-12)
        XCTAssertEqual(rotation, 0.1 + .pi / 2, accuracy: 1e-12)
        XCTAssertEqual(simd_length(center - SIMD2(0, 1)), 0, accuracy: 1e-9)

        let ellipse = SketchEntity.ellipse(
            id: UUID(), center: .zero, radiusX: 3, radiusY: 1, rotation: 0.2
        )
        guard case let .ellipse(_, _, _, _, eRotation) =
                PatternKit.transformed(ellipse, by: t)[0] else {
            return XCTFail("Ellipse should stay an ellipse")
        }
        XCTAssertEqual(eRotation, 0.2 + .pi / 2, accuracy: 1e-12)
    }

    // MARK: - Text to sketch

    private func loopBounds(of entities: [SketchEntity]) -> (min: SIMD2<Double>, max: SIMD2<Double>) {
        var lo = SIMD2<Double>(.infinity, .infinity)
        var hi = SIMD2<Double>(-.infinity, -.infinity)
        for entity in entities {
            guard case let .line(_, a, b) = entity else { continue }
            lo = simd_min(lo, simd_min(a, b))
            hi = simd_max(hi, simd_max(a, b))
        }
        return (lo, hi)
    }

    func testTextIProducesClosedProfile() {
        let entities = TextSketch.glyphEntities(text: "I", height: 10)
        XCTAssertFalse(entities.isEmpty)
        for entity in entities {
            guard case .line = entity else {
                return XCTFail("Text should flatten to line entities")
            }
        }

        let sketch = Sketch(plane: .ground, entities: entities)
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        XCTAssertGreaterThanOrEqual(profiles.count, 1, "The 'I' outline is a closed profile")
        XCTAssertGreaterThan(abs(profiles[0].area), 0)
    }

    func testTextOProducesNestedLoops() {
        let entities = TextSketch.glyphEntities(text: "O", height: 10)
        let sketch = Sketch(plane: .ground, entities: entities)
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        XCTAssertEqual(profiles.count, 2, "Outer outline plus counter hole")

        let outer = profiles.max { abs($0.area) < abs($1.area) }!
        let holes = ProfileDetector.holes(of: outer, among: profiles)
        XCTAssertEqual(holes.count, 1, "Counter loop nests inside the outline")
    }

    func testGlyphHeightMatchesRequested() {
        let height = 10.0
        let entities = TextSketch.glyphEntities(text: "I", height: height)
        let bounds = loopBounds(of: entities)
        let measured = bounds.max.y - bounds.min.y
        XCTAssertEqual(
            measured, height, accuracy: height * 0.1,
            "Cap height scaling puts 'I' within 10% of the requested height"
        )
    }

    func testTextAdvancesFromOrigin() {
        let origin = SIMD2<Double>(5, 3)
        let entities = TextSketch.glyphEntities(text: "II", height: 10, at: origin)
        let bounds = loopBounds(of: entities)
        XCTAssertGreaterThanOrEqual(bounds.min.x, origin.x - 1e-9, "Layout starts at origin")
        XCTAssertGreaterThanOrEqual(bounds.min.y, origin.y - 1e-9, "Baseline sits at origin")

        // Two glyphs → two separate closed profiles, advanced apart.
        let sketch = Sketch(plane: .ground, entities: entities)
        let profiles = ProfileDetector.detectProfiles(in: sketch)
        XCTAssertEqual(profiles.count, 2)
        XCTAssertNotEqual(
            profiles[0].centroid.x, profiles[1].centroid.x, accuracy: 0.5,
            "Second glyph advances along the baseline"
        )
    }
}

// MARK: - Linear pattern directions (line, grid, block)

extension PatternTextTests {

    private func dir(_ axis: SIMD3<Double>, _ distance: Double, _ count: Int,
                     _ type: PatternDirection.DistanceType = .spacing) -> PatternDirection {
        PatternDirection(axis: axis, distanceType: type, distance: distance, count: count)
    }

    func testSpacingAndTotalSteps() {
        XCTAssertEqual(dir(SIMD3(1, 0, 0), 10, 4).step, 10)
        XCTAssertEqual(dir(SIMD3(1, 0, 0), 30, 4, .total).step, 10, accuracy: 1e-12)
        XCTAssertEqual(dir(SIMD3(1, 0, 0), -30, 4, .total).step, -10, accuracy: 1e-12)
        XCTAssertEqual(dir(SIMD3(1, 0, 0), 30, 1, .total).step, 0, "one instance has no step")
        XCTAssertEqual(dir(SIMD3(1, 0, 0), -7, 1).step, -7)
        // Negative spacing steps the other way.
        let spec = PatternSpec(kind: .linear, directions: [dir(SIMD3(0, 1, 0), -5, 3)])
        let t = PatternKit.transforms(for: spec)
        XCTAssertEqual(t.map(\.translation.y), [0, -5, -10])
    }

    func testDirectionsFillTheLegacyFieldsFromTheFirstThatRepeats() {
        let spec = PatternSpec(kind: .linear, directions: [
            dir(SIMD3(1, 0, 0), 9, 1), dir(SIMD3(0, 1, 0), 20, 3, .total), dir(SIMD3(0, 0, 1), 4, 1)])
        XCTAssertEqual(spec.axis, SIMD3(0, 1, 0))
        XCTAssertEqual(spec.count, 3)
        XCTAssertEqual(spec.spacing, 10, accuracy: 1e-12)
        XCTAssertEqual(spec.instanceCount, 3)
        XCTAssertEqual(PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 9, 2), dir(SIMD3(0, 1, 0), 1, 3),
                                                              dir(SIMD3(0, 0, 1), 1, 4)]).instanceCount, 24)
        XCTAssertEqual(PatternSpec(kind: .circular, count: 6).instanceCount, 6)
        XCTAssertEqual(PatternSpec(kind: .linear, count: 5, spacing: 2).instanceCount, 5)
    }

    func testThreeDirectionOrderIsFirstFastest() {
        let spec = PatternSpec(kind: .linear, directions: [
            dir(SIMD3(1, 0, 0), 10, 2), dir(SIMD3(0, 1, 0), 20, 3), dir(SIMD3(0, 0, 1), 30, 2)])
        let t = PatternKit.transforms(for: spec)
        XCTAssertEqual(t.count, 12)
        XCTAssertEqual(t[0].translation, .zero)
        XCTAssertEqual(t[1].translation, SIMD3(10, 0, 0))
        XCTAssertEqual(t[2].translation, SIMD3(0, 20, 0))
        XCTAssertEqual(t[5].translation, SIMD3(10, 40, 0))
        XCTAssertEqual(t[6].translation, SIMD3(0, 0, 30))
        XCTAssertEqual(t[11].translation, SIMD3(10, 40, 30))
        XCTAssertEqual(PatternKit.gridKeys(for: spec)[5], SIMD3(1, 2, 0))
    }

    func testLegacySpecTransformsMatchTheOldCall() {
        let spec = PatternSpec(kind: .linear, axis: SIMD3(0, 2, 0), count: 4, spacing: 3)
        XCTAssertEqual(PatternKit.transforms(for: spec),
                       PatternKit.linearTransforms(direction: SIMD3(0, 2, 0), spacing: 3, count: 4))
    }

    func testSillyStoredValuesDoNotCrash() {
        let nan = Double.nan
        let spec = PatternSpec(kind: .linear, directions: [
            dir(SIMD3(nan, 0, 0), 10, 3), dir(.zero, 5, 2), dir(SIMD3(0, 0, 1), nan, -4)])
        let t = PatternKit.transforms(for: spec)
        XCTAssertEqual(t.count, 6)
        XCTAssertTrue(t.allSatisfy { simd_length($0.translation) == 0 }, "no usable step: copies stay put")
        XCTAssertEqual(PatternKit.transforms(for: PatternSpec(kind: .circular, count: 0, totalAngle: nan)).count, 1)
        XCTAssertEqual(PatternKit.transforms(for: PatternSpec(kind: .linear, count: Int.max, spacing: 1)).count,
                       PatternKit.maxPatternResult)
    }

    func testHugeCountsSaturateInsteadOfTrapping() {
        let huge = 9_000_000_000_000
        let dirs = [dir(SIMD3(1, 0, 0), 1, huge), dir(SIMD3(0, 1, 0), 1, huge), dir(SIMD3(0, 0, 1), 1, huge)]
        let spec = PatternSpec(kind: .linear, directions: dirs)
        XCTAssertEqual(spec.instanceCount, Int.max)
        XCTAssertEqual(PatternKit.saturatingProduct([huge, huge, 3]), Int.max)
        XCTAssertEqual(PatternKit.saturatingProduct([4, 5]), 20)
        XCTAssertEqual(PatternKit.maxQuantity(forDirection: 0, of: dirs, bodyCount: huge), 1)
        // A damaged file with three large counts still builds a bounded grid,
        // and the keys stay in step with the transforms.
        let big = PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 1, 900),
                                                         dir(SIMD3(0, 1, 0), 1, 900), dir(SIMD3(0, 0, 1), 1, 900)])
        let t = PatternKit.transforms(for: big), keys = PatternKit.gridKeys(for: big)
        XCTAssertLessThanOrEqual(t.count, PatternKit.maxPatternResult)
        XCTAssertEqual(t.count, keys.count)
        for (transform, key) in zip(t, keys) {
            XCTAssertEqual(transform.translation, SIMD3(Double(key.x), Double(key.y), Double(key.z)))
        }
        XCTAssertEqual(PatternKit.transforms(for: spec).count, PatternKit.gridKeys(for: spec).count)
    }

    func testMaxQuantityKeepsTheResultWithinTheLimit() {
        let dirs = [dir(SIMD3(1, 0, 0), 1, 5), dir(SIMD3(0, 1, 0), 1, 4), dir(SIMD3(0, 0, 1), 1, 1)]
        XCTAssertEqual(PatternKit.maxQuantity(forDirection: 0, of: dirs, bodyCount: 1), 250)
        XCTAssertEqual(PatternKit.maxQuantity(forDirection: 2, of: dirs, bodyCount: 2), 25)
        XCTAssertEqual(PatternKit.maxQuantity(forDirection: 0, of: [dir(SIMD3(1, 0, 0), 1, 3)], bodyCount: 3), 333)
        XCTAssertGreaterThanOrEqual(PatternKit.maxQuantity(forDirection: 0, of: dirs, bodyCount: 5000), 1)
        XCTAssertEqual(AgentExec.maxPatternCount, PatternKit.maxPatternResult)
    }

    func testDefaultSpacingIsTidyAndClearsTheBody() {
        XCTAssertEqual(PatternKit.defaultSpacing(extent: 50), 60, accuracy: 1e-9)
        XCTAssertEqual(PatternKit.defaultSpacing(extent: 4.81 / 1.2), 4.9, accuracy: 1e-9)
        XCTAssertEqual(PatternKit.defaultSpacing(extent: 121 / 1.2), 130, accuracy: 1e-9)
        XCTAssertEqual(PatternKit.defaultSpacing(extent: 10), 12, accuracy: 1e-9)
        for extent in [0.003, 0.9, 1, 7.7, 99, 1234.5] {
            XCTAssertGreaterThan(PatternKit.defaultSpacing(extent: extent), extent)
        }
        for bad in [0, -3, .nan, .infinity] {
            XCTAssertGreaterThan(PatternKit.defaultSpacing(extent: bad), 0)
        }
    }

    func testATypedQuantityOfAnySizeIsBounded() {
        XCTAssertEqual(PatternKit.quantity(4.6), 5)
        XCTAssertEqual(PatternKit.quantity(-3), 1)
        XCTAssertEqual(PatternKit.quantity(1e30), PatternKit.maxPatternResult)
        XCTAssertEqual(PatternKit.quantity(.infinity), PatternKit.maxPatternResult)
        XCTAssertEqual(PatternKit.quantity(-.infinity), 1)
        XCTAssertEqual(PatternKit.quantity(.nan), 1)
    }

    // MARK: Stable copy identity

    private func ids(_ n: Int) -> [BodyID] { (0..<n).map { _ in BodyID() } }

    func testGrowingTheFirstDirectionOfAGridKeepsEverySurvivingID() {
        let src = BodyID()
        let old = PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 10, 2), dir(SIMD3(0, 1, 0), 10, 2)])
        let oldOut = ids(3)   // keys (1,0) (0,1) (1,1)
        let new = PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 10, 3), dir(SIMD3(0, 1, 0), 10, 2)])
        let out = PatternKit.remappedOutputIDs(oldSpec: old, oldSources: [src], oldOutputs: oldOut,
                                               newSpec: new, newSources: [src])
        // New keys: (1,0) (2,0) (0,1) (1,1) (2,1)
        XCTAssertEqual(out.count, 5)
        XCTAssertEqual(out[0], oldOut[0]); XCTAssertEqual(out[2], oldOut[1]); XCTAssertEqual(out[3], oldOut[2])
        XCTAssertFalse(Set(oldOut).contains(out[1])); XCTAssertFalse(Set(oldOut).contains(out[4]))
        XCTAssertEqual(Set(out).count, 5)
    }

    func testShrinkingThenGrowingKeepsTheSurvivorsAndMintsTheRest() {
        let src = BodyID()
        let three = PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 10, 4)])
        let two = PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 10, 2)])
        let start = ids(3)
        let shrunk = PatternKit.remappedOutputIDs(oldSpec: three, oldSources: [src], oldOutputs: start,
                                                  newSpec: two, newSources: [src])
        XCTAssertEqual(shrunk, [start[0]])
        let grown = PatternKit.remappedOutputIDs(oldSpec: two, oldSources: [src], oldOutputs: shrunk,
                                                 newSpec: three, newSources: [src])
        XCTAssertEqual(grown.first, start[0])
        XCTAssertEqual(grown.count, 3)
        XCTAssertTrue(Set(grown.dropFirst()).isDisjoint(with: start))
    }

    func testAddingASecondDirectionKeepsTheFirstRow() {
        let src = BodyID()
        let line = PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 10, 3)])
        let grid = PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 10, 3), dir(SIMD3(0, 0, 1), 10, 2)])
        let start = ids(2)
        let out = PatternKit.remappedOutputIDs(oldSpec: line, oldSources: [src], oldOutputs: start,
                                               newSpec: grid, newSources: [src])
        XCTAssertEqual(out.count, 5)
        XCTAssertEqual(Array(out.prefix(2)), start)
    }

    func testRemovingASourceBodyDropsOnlyItsCopies() {
        let a = BodyID(), b = BodyID()
        let spec = PatternSpec(kind: .linear, directions: [dir(SIMD3(1, 0, 0), 10, 3)])
        let start = ids(4)   // a: 0,1  b: 2,3
        let out = PatternKit.remappedOutputIDs(oldSpec: spec, oldSources: [a, b], oldOutputs: start,
                                               newSpec: spec, newSources: [b])
        XCTAssertEqual(out, [start[2], start[3]])
    }

    func testAnOlderYOnlyStepReRecordedAsThreeDirectionsKeepsItsIDs() {
        let src = BodyID()
        let old = PatternSpec(kind: .linear, axis: SIMD3(0, 1, 0), count: 4, spacing: 5)
        let new = PatternSpec(kind: .linear, directions: [
            dir(SIMD3(1, 0, 0), 5, 1), dir(SIMD3(0, 1, 0), 5, 4), dir(SIMD3(0, 0, 1), 5, 1)])
        let start = ids(3)
        let out = PatternKit.remappedOutputIDs(oldSpec: old, oldSources: [src], oldOutputs: start,
                                               newSpec: new, newSources: [src])
        XCTAssertEqual(out, start)
    }

    func testChangingAUsedAxisKeepsItsCopiesIDs() {
        let x = SIMD3<Double>(1, 0, 0), y = SIMD3<Double>(0, 1, 0), z = SIMD3<Double>(0, 0, 1)
        let src = BodyID()
        func remap(_ old: [PatternDirection], _ outputs: [BodyID], _ new: [PatternDirection]) -> [BodyID] {
            PatternKit.remappedOutputIDs(
                oldSpec: PatternSpec(kind: .linear, directions: old), oldSources: [src], oldOutputs: outputs,
                newSpec: PatternSpec(kind: .linear, directions: new), newSources: [src])
        }
        let start = ids(2)
        let opened = [dir(x, 10, 3), dir(y, 0, 1), dir(z, 0, 1)]
        XCTAssertEqual(remap(opened, start, [dir(y, 10, 3), dir(y, 0, 1), dir(z, 0, 1)]), start,
                       "the unused Y must not claim the changed direction")
        XCTAssertEqual(remap(opened, start, [dir(y, 10, 3), dir(x, 0, 1), dir(z, 0, 1)]), start,
                       "nor an unused X the recorded one")
        XCTAssertEqual(remap(opened, start, [dir(x, 0, 1), dir(y, 10, 3), dir(z, 0, 1)]), start)
        // An older Y step sits in slot 2; its axis changes there.
        let older = PatternKit.remappedOutputIDs(
            oldSpec: PatternSpec(kind: .linear, axis: y, count: 3, spacing: 5), oldSources: [src], oldOutputs: start,
            newSpec: PatternSpec(kind: .linear, directions: [dir(x, 0, 1), dir(z, 5, 3), dir(z, 0, 1)]),
            newSources: [src])
        XCTAssertEqual(older, start)
        // A grid: the direction left alone keeps its row, the changed one its own.
        let grid = ids(5)
        XCTAssertEqual(remap([dir(x, 10, 3), dir(y, 10, 2)], grid, [dir(z, 10, 3), dir(y, 10, 2)]), grid)
        XCTAssertEqual(remap([dir(x, 10, 3), dir(y, 10, 2)], grid, [dir(y, 10, 3), dir(y, 10, 2)]), grid)
    }

    func testCircularKeepsItsTailBehaviour() {
        let src = BodyID()
        let start = ids(3)
        let out = PatternKit.remappedOutputIDs(
            oldSpec: PatternSpec(kind: .circular, count: 4), oldSources: [src], oldOutputs: start,
            newSpec: PatternSpec(kind: .circular, count: 6), newSources: [src])
        XCTAssertEqual(Array(out.prefix(3)), start)
        XCTAssertEqual(out.count, 5)
    }

    // MARK: Codable

    func testOldJSONDecodesWithoutDirections() throws {
        let json = #"{"kind":"linear","axis":[1,0,0],"count":3,"spacing":10,"totalAngle":6.28,"rotateInstances":true}"#
        let spec = try JSONDecoder().decode(PatternSpec.self, from: Data(json.utf8))
        XCTAssertNil(spec.directions)
        XCTAssertEqual(spec.instanceCount, 3)
        let encoded = String(decoding: try JSONEncoder().encode(spec), as: UTF8.self)
        XCTAssertFalse(encoded.contains("directions"), "an old spec writes no directions key")
    }

    func testDirectionsRoundTrip() throws {
        let spec = PatternSpec(kind: .linear, directions: [
            dir(SIMD3(1, 0, 0), 30, 4, .total), dir(SIMD3(0, 0, 1), -6, 2)])
        let back = try JSONDecoder().decode(PatternSpec.self, from: JSONEncoder().encode(spec))
        XCTAssertEqual(back, spec)
        let extra = BodyRef(producer: FeatureID(), bodyID: BodyID())
        let kind = FeatureKind.pattern(body: BodyRef(producer: FeatureID(), bodyID: BodyID()), spec: spec,
                                       extraBodies: [extra])
        guard case let .pattern(_, backSpec, extras, _) = try JSONDecoder().decode(FeatureKind.self, from: JSONEncoder().encode(kind)) else {
            return XCTFail("expected a pattern")
        }
        XCTAssertEqual(backSpec, spec)
        XCTAssertEqual(extras, [extra])
    }
}
