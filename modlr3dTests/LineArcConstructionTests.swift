import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class LineArcConstructionTests: XCTestCase {
    private static var retained: [EditorViewModel] = []
    private var savedSnapGuidepoints: Bool?

    override func tearDown() {
        if let savedSnapGuidepoints {
            AppSettings.shared.snapToSketchGuidepoints = savedSnapGuidepoints
            self.savedSnapGuidepoints = nil
        }
        super.tearDown()
    }

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "LineArc construction")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func ray(on plane: SketchPlane, at point: SIMD2<Double>) -> Ray {
        Ray(origin: SIMD3<Float>(plane.toWorld(point) + plane.normal * 10),
            direction: SIMD3<Float>(-plane.normal))
    }

    private func startSketch(_ vm: EditorViewModel, tool: SketchTool) {
        vm.startSketch(tool: tool)
        vm.handle(.tap(ray: Ray(origin: SIMD3(50, 10, 50), direction: SIMD3(0, -1, 0))))
    }

    // MARK: - Pure LineArcConstruction geometry

    func testTangentAnchorMatchesLineAndArcEndpoints() throws {
        let lineID = UUID()
        let line = SketchEntity.line(id: lineID, a: SIMD2(0, 0), b: SIMD2(10, 0))
        let atB = try XCTUnwrap(LineArcConstruction.tangentAnchor(
            at: SIMD2(10.05, 0), in: [line], tolerance: 0.2))
        XCTAssertEqual(atB.entityID, lineID)
        XCTAssertEqual(atB.point, SIMD2(10, 0))
        XCTAssertEqual(simd_length(atB.tangent - SIMD2(1, 0)), 0, accuracy: 1e-9)

        let atA = try XCTUnwrap(LineArcConstruction.tangentAnchor(
            at: SIMD2(0, 0.05), in: [line], tolerance: 0.2))
        XCTAssertEqual(atA.point, SIMD2(0, 0))
        XCTAssertEqual(simd_length(atA.tangent - SIMD2(-1, 0)), 0, accuracy: 1e-9)

        // Quarter circle from (10, 0) to (0, 10) centered at (0, 0)
        let arcID = UUID()
        let arc = SketchEntity.arc(id: arcID, center: .zero, radius: 10, startAngle: 0, endAngle: .pi / 2)
        let atArcEnd = try XCTUnwrap(LineArcConstruction.tangentAnchor(
            at: SIMD2(0, 10.05), in: [arc], tolerance: 0.2))
        XCTAssertEqual(atArcEnd.entityID, arcID)
        XCTAssertEqual(simd_length(atArcEnd.tangent - SIMD2(-1, 0)), 0, accuracy: 1e-9)

        let atArcStart = try XCTUnwrap(LineArcConstruction.tangentAnchor(
            at: SIMD2(10.05, 0), in: [arc], tolerance: 0.2))
        XCTAssertEqual(simd_length(atArcStart.tangent - SIMD2(0, -1)), 0, accuracy: 1e-9)
    }

    func testTangentArcBuildsMinorMajorOppositeAndStraightLine() throws {
        let start = SIMD2<Double>(10, 0)
        let tangent = SIMD2<Double>(1, 0)

        // 90° left turn → quarter circle centered at (10, 5), radius 5, ending at (15, 5)
        let minor = try XCTUnwrap(LineArcConstruction.tangentArc(
            id: UUID(), from: start, tangent: tangent, to: SIMD2(15, 5)))
        guard case let .arc(_, c1, r1, s1, e1) = minor else { return XCTFail("Expected minor arc") }
        XCTAssertEqual(simd_length(c1 - SIMD2(10, 5)), 0, accuracy: 1e-9)
        XCTAssertEqual(r1, 5, accuracy: 1e-9)
        XCTAssertEqual(SketchEntity.arcSweep(startAngle: s1, endAngle: e1), .pi / 2, accuracy: 1e-9)

        // Behind start on left side → 270° major arc centered at (10, 5), radius 5, ending at (5, 5)
        let major = try XCTUnwrap(LineArcConstruction.tangentArc(
            id: UUID(), from: start, tangent: tangent, to: SIMD2(5, 5)))
        guard case let .arc(_, c2, r2, s2, e2) = major else { return XCTFail("Expected major arc") }
        XCTAssertEqual(simd_length(c2 - SIMD2(10, 5)), 0, accuracy: 1e-9)
        XCTAssertEqual(r2, 5, accuracy: 1e-9)
        XCTAssertEqual(SketchEntity.arcSweep(startAngle: s2, endAngle: e2), 1.5 * .pi, accuracy: 1e-9)

        // Opposite side (right turn) → center at (10, -5)
        let flipped = try XCTUnwrap(LineArcConstruction.tangentArc(
            id: UUID(), from: start, tangent: tangent, to: SIMD2(15, -5)))
        guard case let .arc(_, c3, r3, s3, e3) = flipped else { return XCTFail("Expected flipped arc") }
        XCTAssertEqual(simd_length(c3 - SIMD2(10, -5)), 0, accuracy: 1e-9)
        XCTAssertEqual(r3, 5, accuracy: 1e-9)
        XCTAssertEqual(SketchEntity.arcSweep(startAngle: s3, endAngle: e3), .pi / 2, accuracy: 1e-9)

        // Nearly collinear forward → flips smoothly to straight line
        let straight = try XCTUnwrap(LineArcConstruction.tangentArc(
            id: UUID(), from: start, tangent: tangent, to: SIMD2(20, 0.1)))
        guard case let .line(_, a, b) = straight else { return XCTFail("Expected straight line snap") }
        XCTAssertEqual(a, start)
        XCTAssertEqual(b, SIMD2(20, 0.1))
    }

    func testArcFromThreePointsOrientationAndCollinearRejection() throws {
        // Upper semicircle through (5, 5)
        let upper = try XCTUnwrap(LineArcConstruction.arcFromThreePoints(
            id: UUID(), start: SIMD2(0, 0), through: SIMD2(5, 5), end: SIMD2(10, 0)))
        guard case let .arc(_, cu, ru, su, eu) = upper else { return XCTFail() }
        XCTAssertEqual(simd_length(cu - SIMD2(5, 0)), 0, accuracy: 1e-9)
        XCTAssertEqual(ru, 5, accuracy: 1e-9)
        XCTAssertEqual(SketchEntity.arcSweep(startAngle: su, endAngle: eu), .pi, accuracy: 1e-9)
        let midUpper = SketchEntity.arcPoint(center: cu, radius: ru, angle: su + .pi / 2)
        XCTAssertGreaterThan(midUpper.y, 0)

        // Major arc passing through (5, 9) when start=(0,0), end=(10,0) → center around (5, 4)?
        // Use circle centered at (0,0) radius 5: start=(5,0), through=(0,-5), end=(0,5) → 270° sweep
        let major = try XCTUnwrap(LineArcConstruction.arcFromThreePoints(
            id: UUID(), start: SIMD2(5, 0), through: SIMD2(0, -5), end: SIMD2(0, 5)))
        guard case let .arc(_, cm, rm, sm, em) = major else { return XCTFail() }
        XCTAssertEqual(simd_length(cm), 0, accuracy: 1e-9)
        XCTAssertEqual(rm, 5, accuracy: 1e-9)
        XCTAssertEqual(SketchEntity.arcSweep(startAngle: sm, endAngle: em), 1.5 * .pi, accuracy: 1e-9)

        // Collinear rejected
        XCTAssertNil(LineArcConstruction.arcFromThreePoints(
            id: UUID(), start: SIMD2(0, 0), through: SIMD2(5, 0), end: SIMD2(10, 0)))
    }

    func testDetectShakeToggleAndCurvedStroke() throws {
        let shake: [SIMD2<Double>] = [
            SIMD2(0, 0), SIMD2(3, 0), SIMD2(1, 0.2), SIMD2(4, 0.1), SIMD2(1.5, 0.3)
        ]
        XCTAssertTrue(LineArcConstruction.detectShakeToggle(samples: shake, minLegLength: 1.0))

        let straight: [SIMD2<Double>] = [
            SIMD2(0, 0), SIMD2(3, 0), SIMD2(6, 0), SIMD2(9, 0), SIMD2(12, 0)
        ]
        XCTAssertFalse(LineArcConstruction.detectShakeToggle(samples: straight, minLegLength: 1.0))
        XCTAssertNil(LineArcConstruction.detectCurvedStroke(
            samples: straight, minChord: 2.0, minBowDistance: 1.0))

        let bowed: [SIMD2<Double>] = [
            SIMD2(0, 0), SIMD2(2.5, 2.0), SIMD2(5, 4.0), SIMD2(7.5, 2.0), SIMD2(10, 0)
        ]
        XCTAssertFalse(LineArcConstruction.detectShakeToggle(samples: bowed, minLegLength: 1.0))
        let peak = try XCTUnwrap(LineArcConstruction.detectCurvedStroke(
            samples: bowed, minChord: 2.0, minBowDistance: 1.0))
        XCTAssertEqual(peak, SIMD2(5, 4.0))
    }

    /// A ~270° hook: most samples lie beyond the chord's ends, yet it never
    /// reverses between legs, so it still reads as a curve.
    func testHookedStrokePastHalfCircleIsCurved() throws {
        // Radius 5 about the origin, from 0° to 270° (CCW).
        let samples: [SIMD2<Double>] = stride(from: 0.0, through: 270.0, by: 10.0).map { deg in
            let a = deg * .pi / 180
            return SIMD2(5 * cos(a), 5 * sin(a))
        }
        XCTAssertNotNil(LineArcConstruction.detectCurvedStroke(
            samples: samples, minChord: 2.0, minBowDistance: 1.0))
    }

    /// A straight back-and-forth shake that drifts sideways overall bows past
    /// the threshold, but it reverses, so it is not a curve.
    func testStraightBackAndForthShakeIsNotCurved() {
        let shake: [SIMD2<Double>] = [
            SIMD2(0, 0), SIMD2(6, 0), SIMD2(0, 1), SIMD2(6, 2), SIMD2(0, 3),
            SIMD2(6, 4), SIMD2(3, 4),
        ]
        XCTAssertTrue(LineArcConstruction.containsReversal(samples: shake, minLegLength: 0.5))
        XCTAssertNil(LineArcConstruction.detectCurvedStroke(
            samples: shake, minChord: 2.0, minBowDistance: 1.0))
    }

    // MARK: - EditorViewModel integration

    func testSetLineArcModeSwitchesToolAndInstruction() throws {
        let vm = try makeViewModel()
        startSketch(vm, tool: .line)
        XCTAssertEqual(vm.lineArcMode, .automatic)
        XCTAssertEqual(vm.mode.sketchTool, .line)

        vm.setLineArcMode(.arc)
        XCTAssertEqual(vm.lineArcMode, .arc)
        XCTAssertEqual(vm.mode.sketchTool, .arc)

        vm.setLineArcMode(.line)
        XCTAssertEqual(vm.lineArcMode, .line)
        XCTAssertEqual(vm.mode.sketchTool, .line)

        vm.setLineArcMode(.automatic)
        XCTAssertEqual(vm.lineArcMode, .automatic)
        XCTAssertEqual(vm.mode.sketchTool, .line)
    }

    func testAutomaticModeTangentArcDragCommitsTangentArcAndLivePreview() throws {
        let vm = try makeViewModel()
        let oldSettings = vm.autoConstrainSettings
        savedSnapGuidepoints = AppSettings.shared.snapToSketchGuidepoints
        defer { vm.autoConstrainSettings = oldSettings }
        vm.autoConstrainSettings.enabled = true
        vm.autoConstrainSettings.pointSnap = true
        vm.autoConstrainSettings.tangent = true
        AppSettings.shared.snapToSketchGuidepoints = true

        startSketch(vm, tool: .line)
        let sketch = try XCTUnwrap(vm.activeSketch)
        let baseLine = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(10, 0))
        vm.session.perform(AddSketchEntityCommand(sketchID: sketch.id, entity: baseLine))

        let plane = sketch.plane
        // Start at line end (10, 0) and drag along a bowed path to (15, 5)
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0))))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(14, 1.5)))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(15, 5)))

        guard case .arc? = vm.pendingEntity else {
            return XCTFail("Expected live tangent arc preview in automatic mode")
        }
        let labels = vm.liveDimensionLabels
        XCTAssertTrue(labels.contains(where: { $0.isArcRadius }), "Live preview should show arc radius")
        XCTAssertTrue(labels.contains(where: { !$0.worldArcPoints.isEmpty }), "Live preview should show sweep angle")
        // Faint full-circle reference batch + pending arc batch
        XCTAssertGreaterThanOrEqual(vm.scene.sketchLines.count, 2)

        vm.endSketchStroke(ray: ray(on: plane, at: SIMD2(15, 5)))
        let updated = try XCTUnwrap(vm.activeSketch)
        guard updated.entities.count == 2,
              case let .arc(_, center, radius, _, _) = updated.entities[1] else {
            return XCTFail("Expected committed arc (count=\(updated.entities.count))")
        }
        XCTAssertEqual(simd_length(center - SIMD2(10, 5)), 0, accuracy: 1e-2)
        XCTAssertEqual(radius, 5, accuracy: 1e-2)
        XCTAssertTrue(updated.constraints.contains(where: { $0.kind == .tangent }))
    }

    func testAutomaticModeStraightDragCommitsStraightLine() throws {
        let vm = try makeViewModel()
        startSketch(vm, tool: .line)
        let plane = try XCTUnwrap(vm.activeSketch?.plane)

        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(0, 0))))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(5, 0)))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0)))
        guard case .line? = vm.pendingEntity else {
            return XCTFail("Expected straight line preview")
        }
        vm.endSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0)))

        let entities = try XCTUnwrap(vm.activeSketch?.entities)
        guard entities.count == 1, case .line = entities[0] else {
            return XCTFail("Expected single straight line entity (count=\(entities.count))")
        }
    }

    func testAutomaticModeShakeTogglesToArcAndBack() throws {
        let vm = try makeViewModel()
        startSketch(vm, tool: .line)
        let sketch = try XCTUnwrap(vm.activeSketch)
        let baseLine = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(10, 0))
        vm.session.perform(AddSketchEntityCommand(sketchID: sketch.id, entity: baseLine))
        let plane = sketch.plane

        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0))))
        // Rapid shake reversals while remaining near the start
        for p in [SIMD2(14.0, 0.0), SIMD2(11.0, 0.2), SIMD2(14.5, 0.1), SIMD2(12.0, 0.3)] {
            vm.updateSketchStroke(ray: ray(on: plane, at: p))
        }
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(15, 5)))
        guard case .arc? = vm.pendingEntity else {
            return XCTFail("Shake in automatic mode should toggle preview to arc")
        }
        vm.endSketchStroke(ray: ray(on: plane, at: SIMD2(15, 5)))
        let entities = try XCTUnwrap(vm.activeSketch?.entities)
        guard entities.count == 2, case .arc = entities[1] else {
            return XCTFail("Expected committed arc after shake toggle (count=\(entities.count))")
        }
    }

    func testDedicatedArcModeStrokeCommitsTangentArcUnderPen() throws {
        let vm = try makeViewModel()
        startSketch(vm, tool: .arc)
        let plane = try XCTUnwrap(vm.activeSketch?.plane)

        // The first move fixes the start tangent along (1, 1); the arc then
        // ends exactly under the pen and commits on lift, selected.
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(0, 0))))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(5, 5)))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0)))
        guard case let .arc(_, previewCenter, previewRadius, _, _)? = vm.pendingEntity else {
            return XCTFail("Expected a live arc preview")
        }
        XCTAssertEqual(simd_length(previewCenter - SIMD2(5, -5)), 0, accuracy: 1e-6)
        XCTAssertEqual(previewRadius, 50.0.squareRoot(), accuracy: 1e-6)
        vm.endSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0)))

        XCTAssertNil(vm.pendingEntity, "A stroke arc commits directly")
        let entities = try XCTUnwrap(vm.activeSketch?.entities)
        XCTAssertEqual(entities.count, 1)
        guard case let .arc(id, c, r, sa, ea) = entities[0] else { return XCTFail("Expected arc") }
        let ends = [SketchEntity.arcPoint(center: c, radius: r, angle: sa),
                    SketchEntity.arcPoint(center: c, radius: r, angle: ea)]
        XCTAssertTrue(ends.contains { simd_length($0 - SIMD2(10, 0)) < 1e-6 })
        XCTAssertTrue(ends.contains { simd_length($0 - SIMD2(0, 0)) < 1e-6 })
        XCTAssertEqual(vm.selectedSketchEntityIDs, [id])
        XCTAssertEqual(vm.selectedSketchPoints.count, 2)
    }

    func testArcStrokesCommitContinueTangentAndModeSwitchKeepsThem() throws {
        let vm = try makeViewModel()
        startSketch(vm, tool: .arc)
        let plane = try XCTUnwrap(vm.activeSketch?.plane)

        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(0, 0))))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(5, 5)))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0)))
        vm.endSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0)))
        XCTAssertEqual(vm.activeSketch?.entities.count, 1)

        // A stroke from the endpoint continues with a tangent arc.
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0))))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(14, 2)))
        vm.endSketchStroke(ray: ray(on: plane, at: SIMD2(14, 2)))
        XCTAssertEqual(vm.activeSketch?.entities.count, 2)

        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(20, 0))))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(22, 1)))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(24, 0)))
        vm.endSketchStroke(ray: ray(on: plane, at: SIMD2(24, 0)))
        XCTAssertEqual(vm.activeSketch?.entities.count, 3)

        vm.setLineArcMode(.line)
        XCTAssertEqual(vm.activeSketch?.entities.count, 3)
    }

    func testAutomaticModeSecondShakeStaysLineEvenWithPriorBow() throws {
        let vm = try makeViewModel()
        startSketch(vm, tool: .line)
        let plane = try XCTUnwrap(vm.activeSketch?.plane)

        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(0, 0))))
        // Initial bow promotes to arc, then an explicit shake toggles back to line.
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(5, 4)))
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(10, 0)))
        guard case .arc? = vm.pendingEntity else {
            return XCTFail("Bowed stroke should enter arc mode")
        }
        for p in [SIMD2(14.0, 0.0), SIMD2(11.0, 0.2), SIMD2(14.5, 0.1), SIMD2(12.0, 0.3)] {
            vm.updateSketchStroke(ray: ray(on: plane, at: p))
        }
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(20, 0)))
        guard case .line? = vm.pendingEntity else {
            return XCTFail("Shake back to line must not re-trigger arc from earlier bow")
        }
        vm.endSketchStroke(ray: ray(on: plane, at: SIMD2(20, 0)))
        let entities = try XCTUnwrap(vm.activeSketch?.entities)
        guard entities.count == 1, case .line = entities[0] else {
            return XCTFail("Expected committed straight line after toggling back (count=\(entities.count))")
        }
    }

    func testAutomaticModeArcDoesNotSnapChordHorizontally() throws {
        let vm = try makeViewModel()
        let oldSettings = vm.autoConstrainSettings
        let oldGrid = AppSettings.shared.snapToGrid
        savedSnapGuidepoints = AppSettings.shared.snapToSketchGuidepoints
        defer {
            vm.autoConstrainSettings = oldSettings
            AppSettings.shared.snapToGrid = oldGrid
        }
        vm.autoConstrainSettings.enabled = true
        vm.autoConstrainSettings.pointSnap = true
        vm.autoConstrainSettings.horizontalVertical = true
        AppSettings.shared.snapToGrid = false
        AppSettings.shared.snapToSketchGuidepoints = true

        startSketch(vm, tool: .line)
        let plane = try XCTUnwrap(vm.activeSketch?.plane)

        XCTAssertTrue(vm.beginSketchStroke(ray: ray(on: plane, at: SIMD2(0, 0))))
        // Bow upward then finish slightly off horizontal (y = 0.25, within H angle tol)
        vm.updateSketchStroke(ray: ray(on: plane, at: SIMD2(5, 4)))
        let release = SIMD2<Double>(10, 0.25)
        vm.updateSketchStroke(ray: ray(on: plane, at: release))
        vm.endSketchStroke(ray: ray(on: plane, at: release))

        let entities = try XCTUnwrap(vm.activeSketch?.entities)
        guard entities.count == 1,
              case let .arc(_, center, radius, startAngle, endAngle) = entities[0] else {
            return XCTFail("Expected committed arc (count=\(entities.count))")
        }
        let pA = SketchEntity.arcPoint(center: center, radius: radius, angle: startAngle)
        let pB = SketchEntity.arcPoint(center: center, radius: radius, angle: endAngle)
        let committedEnd = simd_length(pA - release) <= simd_length(pB - release) ? pA : pB
        XCTAssertEqual(committedEnd.y, 0.25, accuracy: 1e-6,
                       "Arc endpoint must not snap onto horizontal line-inference axis")
    }
}
