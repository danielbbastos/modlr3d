//
//  SketchSelectionOverhaulTests.swift
//  modlr3dTests
//
//  Sketch selection overhaul: shape (region) taps, entering a sketch from a
//  line tap in body mode, additive picks, Pencil double-tap contours, the
//  Exit Sketch follow-up tool (gizmo or Rotate Around Axis on sketch edges),
//  Offset Edge tap-away, and a Pencil drag arming Line/Arc with no tool.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class SketchSelectionOverhaulTests: XCTestCase {
    private static var retained: [AnyObject] = []

    private final class SpyCamera: ViewportCameraControl {
        var worldUnitsPerPoint = 0.01
        var headOnMoves = 0
        var offAxis = 0.0
        var eye: SIMD3<Double>?
        var cameraEyePosition: SIMD3<Double>? { eye }
        func fitScene() {}
        func moveCameraHeadOn(to plane: SketchPlane) { headOnMoves += 1 }
        func animateToStandardView(_ view: StandardView) {}
        func setProjection(orthographic: Bool) {}
        func fitTo(bounds: (min: SIMD3<Float>, max: SIMD3<Float>)) {}
        func worldToScreenPoint(_ world: SIMD3<Double>) -> CGPoint? { nil }
        func offAxisDegrees(to plane: SketchPlane) -> Double { offAxis }
        func orientationCubeLabels() -> [OrientationCube.FaceLabel] { [] }
        func gizmoWorldScale(at origin: SIMD3<Float>) -> Float { 1 }
    }

    private func makeViewModel() throws -> (EditorViewModel, SpyCamera) {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Sketch selection overhaul")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        let camera = SpyCamera()
        vm.cameraControl = camera
        Self.retained.append(vm)
        Self.retained.append(camera)
        return (vm, camera)
    }

    /// An oblique (orbited) ray through the world point of ground-plane local `p`.
    private func oblique(_ p: SIMD2<Double>) -> Ray {
        let target = SketchPlane.ground.toWorld(p)
        let from = target + SIMD3(6, 8, 5)
        return Ray(origin: SIMD3<Float>(from), direction: SIMD3<Float>(simd_normalize(target - from)))
    }

    private func square(_ x0: Double, _ y0: Double, _ w: Double, _ h: Double) -> [SketchEntity] {
        let c: [SIMD2<Double>] = [[x0, y0], [x0 + w, y0], [x0 + w, y0 + h], [x0, y0 + h]]
        return (0..<4).map { .line(id: UUID(), a: c[$0], b: c[($0 + 1) % 4]) }
    }

    @discardableResult
    private func seed(_ vm: EditorViewModel, _ entities: [SketchEntity], name: String = "S") -> Sketch {
        let sketch = Sketch(name: name, plane: .ground, entities: entities)
        vm.session.perform(AddSketchCommand(sketch: sketch))
        return sketch
    }

    private func sketch(_ vm: EditorViewModel, _ id: SketchID) throws -> Sketch {
        try XCTUnwrap(vm.session.document.sketches.first { $0.id == id })
    }

    // MARK: Region taps

    func testRegionTapTogglesTheWholeShapeFromAnObliqueRay() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        vm.handle(.tap(ray: oblique(SIMD2(2, 1.5))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, Set(s.entities.map(\.id)))
        vm.handle(.tap(ray: oblique(SIMD2(2, 1.5))))
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty, "all selected -> toggles off")
        // A drawing tool armed and nothing part-placed: same rule.
        vm.mode = .sketching(s.id, tool: .line)
        vm.handle(.tap(ray: oblique(SIMD2(2, 1.5))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, Set(s.entities.map(\.id)))
    }

    func testLineHitKeepsPriorityOverTheRegion() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        vm.handle(.tap(ray: oblique(SIMD2(2, 0.01))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, [s.entities[0].id])
    }

    // MARK: Body mode

    func testBodyModeLineTapEntersTheSketchWithNoToolAndNoCameraMove() throws {
        let (vm, camera) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.handle(.tap(ray: oblique(SIMD2(2, 0))))
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: nil))
        XCTAssertEqual(vm.selectedSketchEntityIDs, [s.entities[0].id])
        XCTAssertEqual(camera.headOnMoves, 0)
        // Additive: another line joins; tapping a selected one removes it.
        vm.handle(.tap(ray: oblique(SIMD2(4, 1.5))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, [s.entities[0].id, s.entities[1].id])
        vm.handle(.tap(ray: oblique(SIMD2(2, 0))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, [s.entities[1].id])
        // An empty tap still clears.
        vm.handle(.tap(ray: oblique(SIMD2(40, 40))))
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty)
    }

    func testLineTapFromAnOrbitedViewKeepsPerspectiveUntilHeadOn() throws {
        let settings = AppSettings.shared
        let savedFlat = settings.flatSketchView
        defer { settings.flatSketchView = savedFlat }
        settings.flatSketchView = true
        let (vm, camera) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        camera.offAxis = 45
        vm.handle(.tap(ray: oblique(SIMD2(2, 0))))
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: nil))
        XCTAssertFalse(vm.orthographicEnabled, "the camera stayed in 3D, so does the projection")
        XCTAssertFalse(vm.sketchFlat.isFlat)
        XCTAssertTrue(vm.showsNormalToSketch)
        // Passing head-on keeps perspective; Normal to Sketch flattens.
        vm.sketchCameraMoved(offAxisDegrees: 0)
        XCTAssertFalse(vm.orthographicEnabled)
        vm.lookAtSketch()
        XCTAssertTrue(vm.orthographicEnabled)
        XCTAssertEqual(camera.headOnMoves, 1)
        vm.exitSketch()
        XCTAssertFalse(vm.orthographicEnabled)
        // A normal entry (the camera flies head-on) still goes flat at once;
        // an orbit leaves it and coming back head-on doesn't restore it.
        vm.openItemSketch(s.id)
        XCTAssertTrue(vm.orthographicEnabled)
        vm.sketchCameraMoved(offAxisDegrees: 0)
        vm.sketchCameraMoved(offAxisDegrees: 30)
        XCTAssertFalse(vm.orthographicEnabled)
        vm.sketchCameraMoved(offAxisDegrees: 0)
        XCTAssertFalse(vm.orthographicEnabled)
        vm.lookAtSketch()
        XCTAssertTrue(vm.orthographicEnabled)
    }

    func testBodyModeRegionTapStillStartsExtrude() throws {
        let (vm, _) = try makeViewModel()
        seed(vm, square(0, 0, 4, 3))
        vm.handle(.tap(ray: oblique(SIMD2(2, 1.5))))
        XCTAssertEqual(vm.mode, .extruding)
    }

    func testOtherSketchEntitiesAreNotPickableAndDontClearThePicks() throws {
        let (vm, _) = try makeViewModel()
        let a = seed(vm, square(0, 0, 4, 3), name: "A")
        let b = seed(vm, square(10, 0, 4, 3), name: "B")
        vm.openItemSketch(a.id)
        vm.mode = .sketching(a.id, tool: nil)
        vm.handle(.tap(ray: oblique(SIMD2(2, 0))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, [a.entities[0].id])
        vm.handle(.tap(ray: oblique(SIMD2(12, 0))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, [a.entities[0].id], "another sketch's edge is a no-op")
        XCTAssertFalse(vm.selectedSketchEntityIDs.contains(b.entities[0].id))
        vm.handle(.tap(ray: oblique(SIMD2(40, 40))))
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty)
    }

    // MARK: Double tap

    func testSketchModeDoubleTapUnionsTheContour() throws {
        let (vm, _) = try makeViewModel()
        let circle = SketchEntity.circle(id: UUID(), center: SIMD2(20, 20), radius: 1)
        let s = seed(vm, square(0, 0, 4, 3) + [circle])
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        vm.selectedSketchEntityIDs = [circle.id]
        vm.handle(.doubleTap(ray: oblique(SIMD2(2, 0))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, Set(s.entities.map(\.id)), "union, not replace")
    }

    func testPencilDoubleTapInBodyModeSelectsTheContour() throws {
        let (vm, camera) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.tapInput = .pencil
        vm.handle(.doubleTap(ray: oblique(SIMD2(2, 0))))
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: nil))
        XCTAssertEqual(vm.selectedSketchEntityIDs, Set(s.entities.map(\.id)))
        XCTAssertEqual(camera.headOnMoves, 0)
    }

    func testPencilTapThenDoubleTapEndsWithTheFullContour() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.tapInput = .pencil
        vm.handle(.tap(ray: oblique(SIMD2(2, 0))))
        vm.handle(.doubleTap(ray: oblique(SIMD2(2, 0))))
        XCTAssertEqual(vm.selectedSketchEntityIDs, Set(s.entities.map(\.id)))
    }

    // MARK: Exit Sketch

    func testExitWithWholeShapeArmsExtrudeOnIt() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        vm.handle(.tap(ray: oblique(SIMD2(2, 1.5))))
        vm.exitSketch()
        XCTAssertEqual(vm.mode, .extruding, "a shape with an area arms Extrude")
        XCTAssertEqual(vm.toolContext?.profile.sourceEntityIDs, Set(s.entities.map(\.id)))
        XCTAssertFalse(vm.isMoveToolActive)
        XCTAssertNil(vm.openPaletteGroupRequest, "the rail shows the Modify submenu")
    }

    func testTheFirstTapOnAnArmedShapeKeepsTheTool() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder(s.entities.map(\.id))
        vm.exitSketch()
        vm.handle(.tap(ray: oblique(SIMD2(2, 1.5))))
        XCTAssertEqual(vm.mode, .extruding, "the tap that would have armed Extrude")
        vm.handle(.tap(ray: oblique(SIMD2(2, 1.5))))
        XCTAssertNotEqual(vm.mode, .extruding, "the next one finishes it, as after a tap on a fill")
    }

    func testExitWithSeveralShapesExtrudesThemTogetherWithHolesCut() throws {
        let (vm, _) = try makeViewModel()
        let hole = SketchEntity.circle(id: UUID(), center: SIMD2(2, 1.5), radius: 0.5)
        let ellipse = SketchEntity.ellipse(id: UUID(), center: SIMD2(10, 0), radiusX: 2, radiusY: 1, rotation: 0)
        let s = seed(vm, square(0, 0, 4, 3) + [hole, ellipse])
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder(s.entities.map(\.id))
        vm.exitSketch()
        let context = try XCTUnwrap(vm.toolContext)
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(context.holes.map(\.sourceEntityIDs), [[hole.id]])
        XCTAssertEqual(context.extraProfiles.map(\.profile.sourceEntityIDs), [[ellipse.id]])
    }

    func testTappingAroundTheHoleJustDrawnTakesTheRing() throws {
        let (vm, _) = try makeViewModel()
        let hole = SketchEntity.circle(id: UUID(), center: SIMD2(5, 5), radius: 2)
        let outline = square(0, 0, 10, 10)
        let s = seed(vm, outline + [hole])
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder([hole.id])
        vm.exitSketch()
        XCTAssertEqual(vm.toolContext?.profile.sourceEntityIDs, [hole.id])
        vm.handle(.tap(ray: oblique(SIMD2(1, 1))))
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.profile.sourceEntityIDs, Set(outline.map(\.id)))
        XCTAssertEqual(vm.toolContext?.holes.map(\.sourceEntityIDs), [[hole.id]], "the hole stays a hole")
        XCTAssertEqual(vm.toolContext?.extraProfiles.count, 0)
    }

    func testAShapesHoleIsNoSweepPath() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 10, 10) + square(4, 4, 2, 2))
        vm.mode = .idle
        vm.selectSketchEntitiesInOrder(s.entities.map(\.id))
        vm.beginCreate(.sweep)
        XCTAssertEqual(vm.mode, .pickingSweepPath)
        XCTAssertEqual(vm.toolContext?.holes.count, 1)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, [])
    }

    func testLoftTakesTheSelectedShapesInPickOrder() throws {
        let (vm, _) = try makeViewModel()
        let circles = (0..<3).map { SketchEntity.circle(id: UUID(), center: .zero, radius: 5 - Double($0)) }
        for (k, circle) in circles.enumerated() {
            let plane = SketchPlane(origin: SIMD3(0, 10 * Double(k), 0),
                                    xAxis: SketchPlane.ground.xAxis, yAxis: SketchPlane.ground.yAxis)
            vm.session.perform(AddSketchCommand(sketch: Sketch(name: "L\(k)", plane: plane, entities: [circle])))
        }
        vm.mode = .idle
        vm.selectSketchEntitiesInOrder([circles[2].id, circles[0].id, circles[1].id])
        vm.beginCreate(.loft)
        XCTAssertEqual(vm.mode, .pickingLoftProfiles)
        let picked = [[circles[2].id], [circles[0].id], [circles[1].id]].map(Set.init)
        XCTAssertEqual(vm.toolContext?.loftSections.map(\.input.profile.sourceEntityIDs), picked)
        vm.cancelLoftProfilePick()
        XCTAssertEqual(vm.toolContext?.pickedProfiles.map(\.input.profile.sourceEntityIDs), picked,
                       "Cancel keeps them picked")
        XCTAssertEqual(vm.toolContext?.distance, 0)
    }

    func testSweepTakesTheSelectedShapeAndPath() throws {
        let (vm, _) = try makeViewModel()
        let ellipse = SketchEntity.ellipse(id: UUID(), center: .zero, radiusX: 2, radiusY: 1, rotation: 0)
        _ = seed(vm, [ellipse])
        let up = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(0, 10))
        let across = SketchEntity.line(id: UUID(), a: SIMD2(0, 10), b: SIMD2(10, 10))
        let wall = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        vm.session.perform(AddSketchCommand(sketch: Sketch(name: "W", plane: wall, entities: [up, across])))
        vm.mode = .idle
        vm.selectSketchEntitiesInOrder([across.id, ellipse.id, up.id])
        vm.beginCreate(.sweep)
        XCTAssertEqual(vm.mode, .pickingSweepPath)
        XCTAssertNil(vm.pendingCreateTool)
        XCTAssertEqual(vm.toolContext?.profile.sourceEntityIDs, [ellipse.id])
        XCTAssertEqual(Set(vm.toolContext?.sweepPathEntityIDs ?? []), [up.id, across.id])
        XCTAssertEqual(vm.toolContext?.sweepDesign?.path.count, 2)
    }

    func testRemovingAMiddleSegmentSaysWhatElseCameOff() throws {
        let (vm, _) = try makeViewModel()
        let ellipse = SketchEntity.ellipse(id: UUID(), center: .zero, radiusX: 2, radiusY: 1, rotation: 0)
        _ = seed(vm, [ellipse])
        let corners = [SIMD2<Double>(0, 0), SIMD2(0, 10), SIMD2(10, 10), SIMD2(10, 20)]
        let lines = (0..<3).map { SketchEntity.line(id: UUID(), a: corners[$0], b: corners[$0 + 1]) }
        let wall = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        vm.session.perform(AddSketchCommand(sketch: Sketch(name: "W", plane: wall, entities: lines)))
        vm.mode = .idle
        vm.selectSketchEntitiesInOrder([ellipse.id] + lines.map(\.id))
        vm.beginCreate(.sweep)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, lines.map(\.id))
        XCTAssertNil(vm.notice)
        vm.toggleSweepPathEntity(lines[1].id)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, [lines[0].id])
        XCTAssertEqual(vm.notice, "1 more segment came off, as the path has to stay connected.")
    }

    func testACreateToolWithNoShapeSelectedWaitsForATap() throws {
        let (vm, _) = try makeViewModel()
        let line = SketchEntity.line(id: UUID(), a: SIMD2(8, 0), b: SIMD2(9, 0))
        _ = seed(vm, square(0, 0, 4, 3) + [line])
        vm.mode = .idle
        vm.selectSketchEntitiesInOrder([line.id])
        vm.beginCreate(.sweep)
        XCTAssertEqual(vm.pendingCreateTool, .sweep)
        XCTAssertNil(vm.toolContext)
    }

    func testExitWithNothingSelectedIsPlain() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.exitSketch()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty)
        XCTAssertFalse(vm.isMoveToolActive)
        XCTAssertNil(vm.openPaletteGroupRequest)
    }

    func testExitWithLoneOpenEdgesStaysIdleWithTheSelection() throws {
        let (vm, _) = try makeViewModel()
        let l1 = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(2, 0))
        let l2 = SketchEntity.line(id: UUID(), a: SIMD2(5, 0), b: SIMD2(7, 0))
        let s = seed(vm, [l1, l2])
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder([l1.id, l2.id])
        vm.exitSketch()
        XCTAssertEqual(vm.mode, .idle, "collinear remainder cannot hinge on the axis")
        XCTAssertEqual(vm.selectedSketchEntityIDs, [l1.id, l2.id])
        XCTAssertTrue(vm.isMoveToolActive, "open edges with no hinge arm Transform > Move")
        XCTAssertEqual(vm.openPaletteGroupRequest, "Transform")
    }

    private func hingeSketch(_ vm: EditorViewModel) -> (Sketch, SketchEntity, SketchEntity) {
        let axis = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(4, 0))
        let arm = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(0, 3))
        return (seed(vm, [axis, arm]), axis, arm)
    }

    func testExitWithLineAndAdjacentEdgeOpensRotateAroundAxisOnTheLine() throws {
        let (vm, _) = try makeViewModel()
        let (s, axis, arm) = hingeSketch(vm)
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        vm.exitSketch()
        XCTAssertEqual(vm.mode, .rotatingAroundAxis)
        let state = try XCTUnwrap(vm.rotateAxisState)
        XCTAssertEqual(state.axisPoint, SIMD3(0, 0, 0))
        let dir = try XCTUnwrap(state.axisDirection)
        XCTAssertEqual(simd_distance(dir, SIMD3(1, 0, 0)), 0, accuracy: 1e-9)
        XCTAssertEqual(state.sketchBaselines.first?.ids, [arm.id])
        XCTAssertTrue(vm.isRotateToolActive, "the hinge case arms Transform > Rotate")
        XCTAssertFalse(vm.isMoveToolActive)
        XCTAssertEqual(vm.openPaletteGroupRequest, "Transform")

        // Preview tilts the arm off the plane (split sketch), cancel restores.
        vm.setRotateAngle(90)
        XCTAssertEqual(vm.session.document.sketches.count, 2)
        vm.cancelRotateAxis()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(vm.session.document.sketches.count, 1)
        XCTAssertEqual(try sketch(vm, s.id), s)

        // Commit is one undo step.
        vm.selectedSketchEntityIDs = []
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        vm.exitSketch()
        let depth = vm.session.undoStack.undoCommands.count
        vm.setRotateAngle(90)
        vm.commitRotateAxis()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)
        XCTAssertEqual(vm.session.document.sketches.count, 2)
        let moved = try XCTUnwrap(vm.session.document.sketches.first { $0.id != s.id })
        guard case let .line(_, a, b) = try XCTUnwrap(moved.entities.first) else { return XCTFail() }
        let ends = [moved.plane.toWorld(a), moved.plane.toWorld(b)]
        XCTAssertTrue(ends.contains { simd_distance($0, SIMD3(0, 3, 0)) < 1e-6 }, "\(ends)")
        vm.undo()
        XCTAssertEqual(vm.session.document.sketches.count, 1)
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testAxisPrefersAHingeThenPickOrder() {
        let apart = SketchEntity.line(id: UUID(), a: SIMD2(10, 0), b: SIMD2(14, 0))
        let axis = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(4, 0))
        let arm = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(0, 3))
        let far = SketchEntity.line(id: UUID(), a: SIMD2(10, 0), b: SIMD2(10, 3))
        let sketch = Sketch(name: "x", plane: .ground, entities: [apart, axis, arm, far])
        // `apart` is first picked but touches `far` only: a hinge still beats order.
        let choice = EditorViewModel.rotationAxisChoice(order: [apart.id, axis.id, arm.id], in: sketch)
        XCTAssertNotNil(choice)
        XCTAssertEqual(choice?.remainder.contains(choice!.axis), false)
    }

    // MARK: Offset tap-away

    private func offsetSetup(_ vm: EditorViewModel) -> Sketch {
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.startSketch(tool: .offset)
        return s
    }

    func testOffsetEmptyTapCommitsThenDeselectsTheTool() throws {
        let (vm, _) = try makeViewModel()
        let s = offsetSetup(vm)
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: .offset))
        vm.handle(.tap(ray: oblique(SIMD2(2, 0))))
        XCTAssertTrue(vm.hasSketchOffsetSource)
        let before = vm.activeSketch!.entities.count
        vm.handle(.tap(ray: oblique(SIMD2(40, 40))))
        XCTAssertEqual(vm.activeSketch!.entities.count, before + 4)
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: nil))
        XCTAssertFalse(vm.hasSketchOffsetSource)
    }

    func testOffsetEmptyTapWithNoPickJustDeselects() throws {
        let (vm, _) = try makeViewModel()
        let s = offsetSetup(vm)
        let before = vm.activeSketch!.entities.count
        vm.handle(.tap(ray: oblique(SIMD2(40, 40))))
        XCTAssertEqual(vm.activeSketch!.entities.count, before)
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: nil))
    }

    func testOffsetTapOnTheArrowIsNotATapAway() throws {
        let (vm, _) = try makeViewModel()
        let s = offsetSetup(vm)
        vm.handle(.tap(ray: oblique(SIMD2(2, 0))))
        let handle = try XCTUnwrap(vm.sketchOffsetHandle)
        let before = vm.activeSketch!.entities.count
        vm.handle(.tap(ray: oblique(handle.tip(distance: vm.sketchOffsetDistance))))
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: .offset), "the arrow keeps the tool")
        XCTAssertTrue(vm.hasSketchOffsetSource)
        XCTAssertEqual(vm.activeSketch!.entities.count, before, "nothing committed")
    }

    func testOtherSketchLineBehindABodyDoesNotBlockTheClear() throws {
        let (vm, _) = try makeViewModel()
        let a = seed(vm, square(0, 0, 4, 3), name: "A")
        seed(vm, square(10, 0, 4, 3), name: "B")
        var transform = Transform3D()
        transform.translation = SIMD3(12, 3, 0)
        vm.session.perform(AddBodyCommand(body: Body(
            name: "Box", transform: transform,
            euclidMesh: .primitive(.box(width: 20, depth: 20, height: 2)), revision: 1)))
        vm.openItemSketch(a.id)
        vm.mode = .sketching(a.id, tool: nil)
        vm.selectedSketchEntityIDs = [a.entities[0].id]
        vm.handle(.tap(ray: oblique(SIMD2(12, 0))))
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty, "a hidden line is an empty tap")
    }

    func testRepickingARotatingLineSwapsItWithTheOldAxis() throws {
        let (vm, _) = try makeViewModel()
        let axis = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(4, 0))
        let arm = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(0, 3))
        let top = SketchEntity.line(id: UUID(), a: SIMD2(0, 3), b: SIMD2(4, 3))
        let s = seed(vm, [axis, arm, top])
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id, top.id])
        vm.exitSketch()
        XCTAssertEqual(vm.rotateAxisState?.axisEntityID, axis.id)
        vm.setRotateAngle(90)
        // The arm has turned away; tap where it WAS.
        vm.handle(.tap(ray: oblique(SIMD2(0, 1.5))))
        let state = try XCTUnwrap(vm.rotateAxisState)
        XCTAssertEqual(vm.mode, .rotatingAroundAxis)
        XCTAssertEqual(state.axisEntityID, arm.id)
        XCTAssertEqual(state.sketchBaselines.first?.ids, [axis.id, top.id])
        let dir = try XCTUnwrap(state.axisDirection)
        XCTAssertEqual(abs(simd_dot(dir, SIMD3(0, 0, 1))), 1, accuracy: 1e-9)
        vm.cancelRotateAxis()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testRepickIgnoresThePreviewsTurnedCopy() throws {
        let (vm, _) = try makeViewModel()
        let axis = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(4, 0))
        let arm = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(0, 3))
        let s = seed(vm, [axis, arm])
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        vm.exitSketch()
        vm.setRotateAngle(90)
        XCTAssertEqual(vm.session.document.sketches.count, 2, "the arm is previewed in a split copy")
        // Tap the arm where the preview shows it, standing up off the ground.
        let target = SIMD3<Double>(0, 1.5, 0)
        let from = target + SIMD3(6, 8, 5)
        vm.handle(.tap(ray: Ray(origin: SIMD3<Float>(from),
                                direction: SIMD3<Float>(simd_normalize(target - from)))))
        XCTAssertNotEqual(vm.rotateAxisState?.axisEntityID, arm.id, "the turned copy isn't pickable")
    }

    func testRepickingAnOutsideLineTurnsTheOldAxisToo() throws {
        let (vm, _) = try makeViewModel()
        let axis = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(4, 0))
        let arm = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(0, 3))
        let s = seed(vm, [axis, arm])
        let outside = SketchEntity.line(id: UUID(), a: SIMD2(20, 0), b: SIMD2(20, 6))
        seed(vm, [outside], name: "B")
        vm.openItemSketch(s.id)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        vm.exitSketch()
        vm.handle(.tap(ray: oblique(SIMD2(20, 3))))
        let state = try XCTUnwrap(vm.rotateAxisState)
        XCTAssertEqual(state.axisEntityID, outside.id)
        XCTAssertEqual(state.sketchBaselines.first?.ids, [axis.id, arm.id], "every pick but the axis turns")
        vm.cancelRotateAxis()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    // MARK: Pencil drag with no tool

    func testPencilDragWithNoToolArmsLineArcAndDraws() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        XCTAssertTrue(vm.beginSketchStroke(ray: oblique(SIMD2(20, 20)), isPencil: true))
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: .line))
        vm.updateSketchStroke(ray: oblique(SIMD2(26, 20)))
        vm.endSketchStroke(ray: oblique(SIMD2(26, 20)))
        XCTAssertGreaterThan(vm.activeSketch!.entities.count, 4)
    }

    func testFingerDragWithNoToolStillOrbits() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        XCTAssertFalse(vm.beginSketchStroke(ray: oblique(SIMD2(20, 20)), isPencil: false))
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: nil))
    }

    func testPencilDragOnAnEntityKeepsEditingItInsteadOfArming() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        _ = vm.beginSketchStroke(ray: oblique(SIMD2(2, 0)), isPencil: true)
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: nil))
    }

    // MARK: Pen drag on a selection, no gizmo

    /// A straight-down ray through ground-plane local `p`.
    private func down(_ p: SIMD2<Double>) -> Ray {
        Ray(origin: SIMD3<Float>(SketchPlane.ground.toWorld(p) + SIMD3(0, 10, 0)),
            direction: SIMD3(0, -1, 0))
    }

    private func line(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> SketchEntity {
        .line(id: UUID(), a: a, b: b)
    }

    private func endpoints(_ vm: EditorViewModel, _ id: UUID) -> [SIMD2<Double>] {
        guard case let .line(_, a, b)? = vm.activeSketch?.entities.first(where: { $0.id == id }) else { return [] }
        return [a, b]
    }

    private func dragSketch(_ vm: EditorViewModel, from a: SIMD2<Double>, to b: SIMD2<Double>) -> Bool {
        let began = vm.beginSketchStroke(ray: down(a))
        vm.updateSketchStroke(ray: down(b))
        vm.endSketchStroke(ray: down(b))
        return began
    }

    /// Three loose lines in one sketch, open for editing with no tool armed.
    private func looseLines(_ vm: EditorViewModel) -> (Sketch, [SketchEntity]) {
        let ls = [line(SIMD2(0, 0), SIMD2(4, 0)), line(SIMD2(10, 0), SIMD2(14, 0)),
                  line(SIMD2(0, 8), SIMD2(4, 8))]
        let s = seed(vm, ls)
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        return (s, ls)
    }

    func testDraggingASelectedEntityOfAMultiSelectionMovesThemAllInOneUndoStep() throws {
        let (vm, _) = try makeViewModel()
        let snap = AppSettings.shared.snapToGrid
        AppSettings.shared.snapToGrid = false
        defer { AppSettings.shared.snapToGrid = snap }
        let (s, ls) = looseLines(vm)
        vm.selectSketchEntitiesInOrder([ls[0].id, ls[1].id])
        let depth = vm.session.undoStack.undoCommands.count
        XCTAssertTrue(dragSketch(vm, from: SIMD2(2, 0), to: SIMD2(2, 5)))
        for (id, expected) in [(ls[0].id, [SIMD2<Double>(0, 5), SIMD2(4, 5)]),
                               (ls[1].id, [SIMD2<Double>(10, 5), SIMD2(14, 5)])] {
            for (got, want) in zip(endpoints(vm, id), expected) {
                XCTAssertEqual(simd_distance(got, want), 0, accuracy: 1e-6)
            }
        }
        XCTAssertEqual(endpoints(vm, ls[2].id), [SIMD2(0, 8), SIMD2(4, 8)], "unselected line stays")
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)
        XCTAssertEqual(vm.selectedSketchEntityIDs, [ls[0].id, ls[1].id], "selection survives the drag")
        vm.undo()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testWithLineArmedDraggingAPickedEdgeMovesTheWholePickedShape() throws {
        let (vm, _) = try makeViewModel()
        let snap = AppSettings.shared.snapToGrid
        AppSettings.shared.snapToGrid = false
        defer { AppSettings.shared.snapToGrid = snap }
        let s = seed(vm, square(0, 0, 10, 6))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: .line)
        // Pick every edge by tapping it, as the double-tapped contour does.
        for mid in [SIMD2<Double>(5, 0), SIMD2(10, 3), SIMD2(5, 6), SIMD2(0, 3)] {
            vm.handle(.tap(ray: down(mid)))
        }
        XCTAssertEqual(vm.selectedSketchEntityIDs, Set(s.entities.map(\.id)))
        XCTAssertTrue(vm.sketchSelectionPicked)
        let depth = vm.session.undoStack.undoCommands.count
        XCTAssertTrue(dragSketch(vm, from: SIMD2(10, 3), to: SIMD2(13, 5)))
        let moved = try sketch(vm, s.id)
        XCTAssertEqual(moved.entities.count, 4, "the drag drew nothing")
        for (before, after) in zip(s.entities, moved.entities) {
            guard case let .line(_, a0, b0) = before, case let .line(_, a1, b1) = after else { return XCTFail() }
            XCTAssertEqual(simd_distance(a1, a0 + SIMD2(3, 2)), 0, accuracy: 1e-6, "every edge moves, not just the dragged one")
            XCTAssertEqual(simd_distance(b1, b0 + SIMD2(3, 2)), 0, accuracy: 1e-6)
        }
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)
        XCTAssertEqual(vm.mode, .sketching(s.id, tool: .line), "Line/Arc stays armed")
        vm.undo()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testContourJoinsEndsWithinTheWeldToleranceOnly() {
        // Solver residue leaves ends a hair apart: still one contour, as the
        // filled region is. A real gap is not.
        let a = line(SIMD2(0, 0), SIMD2(4, 0))
        let b = line(SIMD2(4.00004, 0.00003), SIMD2(4, 3))
        let c = line(SIMD2(4, 3), SIMD2(0, 0.00005))
        let far = line(SIMD2(4.01, 3), SIMD2(8, 3))
        let ids = ProfileDetector.connectedEntityIDs(from: a.id, in: [a, b, c, far])
        XCTAssertEqual(ids, [a.id, b.id, c.id])
    }

    func testSecondTapOnTheJustShownLengthLabelSelectsTheContour() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 10, 6))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: .line)
        vm.handle(.tap(ray: down(SIMD2(10, 3))))
        let tapped = s.entities[1].id
        XCTAssertEqual(vm.selectedSketchEntityIDs, [tapped])
        let label = try XCTUnwrap(vm.sketchDimensionLabels.first {
            $0.refs.contains { $0.entityID == tapped } })
        vm.beginDimensionEdit(label) // the double-tap's second tap
        XCTAssertNil(vm.editingDimension, "no keypad")
        XCTAssertEqual(vm.selectedSketchEntityIDs, Set(s.entities.map(\.id)))
    }

    func testConstructionModeDashesTheStrokeBeingDrawn() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, [])
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: .line)
        func previewSegmentCount() -> Int {
            vm.scene.sketchLines.filter { $0.color == SIMD4<Float>(0.20, 0.48, 0.95, 1) }
                .map(\.segments.count).reduce(0, +)
        }
        XCTAssertTrue(vm.beginSketchStroke(ray: down(SIMD2(0, 0))))
        vm.updateSketchStroke(ray: down(SIMD2(40, 0)))
        XCTAssertEqual(previewSegmentCount(), 2, "a plain stroke previews solid")
        vm.endSketchStroke(ray: down(SIMD2(40, 0)))
        vm.sketchConstructionMode = true
        XCTAssertTrue(vm.beginSketchStroke(ray: down(SIMD2(0, 10))))
        vm.updateSketchStroke(ray: down(SIMD2(40, 10)))
        XCTAssertGreaterThan(previewSegmentCount(), 2, "a construction stroke previews dashed")
    }

    func testArcEndsShowPointDots() throws {
        let (vm, _) = try makeViewModel()
        let arc = SketchEntity.arc(id: UUID(), center: .zero, radius: 5, startAngle: 0, endAngle: .pi / 2)
        // Its start shares a line's end: that end keeps one dot, not two.
        let joined = line(SIMD2(5, 0), SIMD2(10, 0))
        let s = seed(vm, [arc, joined])
        vm.openItemSketch(s.id)
        let ends = vm.sketchPointMarkers.map(\.world)
        for local in [SIMD2<Double>(5, 0), SIMD2(0, 5)] {
            let w = SIMD3<Float>(s.plane.toWorld(local))
            XCTAssertEqual(ends.filter { simd_distance($0, w) < 1e-4 }.count, 1, "\(local)")
        }
    }

    func testOrbitedSketchFillsItsRegionsAndATapInsideArmsExtrude() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 10, 6))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: .line)
        XCTAssertTrue(vm.scene.profileFills.isEmpty, "flat: regions stay clear")
        vm.lookAtSketchAvailable = true // orbited off head-on
        XCTAssertFalse(vm.scene.profileFills.isEmpty, "seen in 3D: the region fills")
        vm.handle(.tap(ray: down(SIMD2(5, 3))))
        guard case .extruding = vm.mode else { return XCTFail("expected Extrude, got \(vm.mode)") }
        XCTAssertNil(vm.activeSketch)
    }

    func testOrbitedSketchEdgeTapStillSelectsTheEdge() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 10, 6))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: .line)
        vm.lookAtSketchAvailable = true
        vm.handle(.tap(ray: down(SIMD2(10, 3))))
        XCTAssertEqual(vm.activeSketch?.id, s.id)
        XCTAssertEqual(vm.selectedSketchEntityIDs, [s.entities[1].id])
    }

    func testOnlyAnEmptyCanvasTapCountsAsEmpty() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 10, 6))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        let start = vm.emptyCanvasTapCount
        vm.handle(.tap(ray: down(SIMD2(10, 3)))) // an edge
        vm.handle(.tap(ray: down(SIMD2(5, 3))))  // inside the square
        XCTAssertEqual(vm.emptyCanvasTapCount, start)
        vm.handle(.tap(ray: down(SIMD2(60, 60)))) // empty grid
        XCTAssertEqual(vm.emptyCanvasTapCount, start + 1)
    }

    func testAnExtrudedRegionStopsFillingAndItsLinesGoButTheOtherShapeStays() async throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 10, 6) + square(30, 0, 8, 8))
        await vm.session.rebuildsSettled()
        vm.mode = .idle
        XCTAssertEqual(vm.scene.profileFills.count, 2)
        vm.handle(.tap(ray: down(SIMD2(5, 3))))
        await vm.session.rebuildsSettled()
        guard case .extruding = vm.mode else { return XCTFail("expected Extrude, got \(vm.mode)") }
        vm.setExtrudeDistance(5)
        await vm.session.rebuildsSettled()
        vm.commitTool()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.session.document.bodies.count, 1)
        let sketch = try XCTUnwrap(vm.session.document.sketches.first { $0.id == s.id })
        XCTAssertFalse(sketch.isHidden, "the other square still needs it")
        XCTAssertEqual(vm.scene.profileFills.count, 1, "the used square no longer fills")
        // The used square's lines are gone; the other square's 4 remain.
        let lineSegments = vm.scene.sketchLines.map(\.segments.count).reduce(0, +)
        XCTAssertEqual(lineSegments, 4 * 2)
    }

    func testAnEdgeSharedWithAnUnusedRegionStays() async throws {
        // A 18 × 6 rectangle split at x = 10: the bottom, top and divider
        // also bound the right-hand region, so extruding the left one hides
        // only its own left edge.
        let (vm, _) = try makeViewModel()
        let left = line(SIMD2(0, 0), SIMD2(0, 6))
        let s = seed(vm, [line(SIMD2(0, 0), SIMD2(18, 0)), line(SIMD2(18, 0), SIMD2(18, 6)),
                          line(SIMD2(18, 6), SIMD2(0, 6)), left, line(SIMD2(10, 0), SIMD2(10, 6))])
        await vm.session.rebuildsSettled()
        vm.mode = .idle
        XCTAssertEqual(vm.scene.profileFills.count, 2)
        vm.handle(.tap(ray: down(SIMD2(5, 3))))
        await vm.session.rebuildsSettled()
        guard case .extruding = vm.mode else { return XCTFail("expected Extrude, got \(vm.mode)") }
        vm.setExtrudeDistance(5)
        await vm.session.rebuildsSettled()
        vm.commitTool()
        await vm.session.rebuildsSettled()
        let after = try sketch(vm, s.id)
        XCTAssertEqual(vm.consumedEntityIDs(of: after), [left.id])
        XCTAssertEqual(vm.scene.profileFills.count, 1, "the right region still fills")
    }

    func testDraggingAnUnselectedEntityOnlyMovesThatEntity() throws {
        let (vm, _) = try makeViewModel()
        let snap = AppSettings.shared.snapToGrid
        AppSettings.shared.snapToGrid = false
        defer { AppSettings.shared.snapToGrid = snap }
        let (_, ls) = looseLines(vm)
        vm.selectSketchEntitiesInOrder([ls[0].id, ls[1].id])
        XCTAssertTrue(dragSketch(vm, from: SIMD2(2, 8), to: SIMD2(2, 6)))
        XCTAssertEqual(endpoints(vm, ls[2].id), [SIMD2(0, 6), SIMD2(4, 6)])
        XCTAssertEqual(endpoints(vm, ls[0].id), [SIMD2(0, 0), SIMD2(4, 0)])
        XCTAssertEqual(endpoints(vm, ls[1].id), [SIMD2(10, 0), SIMD2(14, 0)])
    }

    func testDraggingTheOnlySelectedEntityKeepsTheSingleEntityDrag() throws {
        let (vm, _) = try makeViewModel()
        let snap = AppSettings.shared.snapToGrid
        AppSettings.shared.snapToGrid = false
        defer { AppSettings.shared.snapToGrid = snap }
        let (_, ls) = looseLines(vm)
        vm.selectSketchEntitiesInOrder([ls[0].id])
        XCTAssertTrue(dragSketch(vm, from: SIMD2(2, 0), to: SIMD2(2, 3)))
        XCTAssertEqual(endpoints(vm, ls[0].id), [SIMD2(0, 3), SIMD2(4, 3)])
        XCTAssertEqual(endpoints(vm, ls[1].id), [SIMD2(10, 0), SIMD2(14, 0)])
    }

    func testNoSelectionGizmoIsDrawnWhileSketching() throws {
        let (vm, _) = try makeViewModel()
        let (_, ls) = looseLines(vm)
        let gizmoBlue = SIMD4<Float>(0.0, 0.60, 1.0, 1)
        vm.selectSketchEntitiesInOrder([ls[0].id, ls[1].id])
        XCTAssertFalse(vm.scene.sketchLines.contains { $0.color == gizmoBlue })
        XCTAssertFalse(vm.scene.sketchLines.contains { $0.segments.count >= 96 },
                       "no rotate ring (48 segments) around the selection")
    }

    // MARK: Transform tools on sketch selections

    func testBeginMoveToolWithASketchSelectionArmsAndCancelDropsTheSelection() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, [line(SIMD2(0, 0), SIMD2(4, 0)), line(SIMD2(0, 3), SIMD2(4, 3))])
        vm.selectedSketchEntityIDs = [s.entities[0].id]
        XCTAssertTrue(vm.canTransformModelSketches)
        XCTAssertFalse(vm.isMoveToolActive)
        vm.beginMoveTool()
        XCTAssertTrue(vm.isMoveToolActive)
        vm.cancelMoveTool()
        XCTAssertFalse(vm.isMoveToolActive)
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty)
        vm.selectedSketchEntityIDs = [s.entities[0].id]
        vm.beginMoveTool()
        vm.selectedSketchEntityIDs = []
        vm.selectedSketchEntityIDs = [s.entities[1].id]
        XCTAssertFalse(vm.isMoveToolActive, "emptying the selection disarms the tool")
    }

    func testBeginRotateToolWithAHingeUsesTheAxis() throws {
        let (vm, _) = try makeViewModel()
        let (s, axis, arm) = hingeSketch(vm)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        vm.beginRotateTool()
        XCTAssertTrue(vm.isRotateToolActive)
        let state = try XCTUnwrap(vm.rotateAxisState)
        XCTAssertTrue(state.hasAxis)
        XCTAssertEqual(state.axisEntityID, axis.id)
        XCTAssertEqual(state.sketchBaselines.first?.ids, [arm.id])
        vm.cancelRotateTool()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testBeginRotateToolWithNoAxisAmongThePicksWaitsForAnAxisTap() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(0, 0), SIMD2(4, 0))
        let b = line(SIMD2(10, 0), SIMD2(14, 0))
        let c = line(SIMD2(0, 5), SIMD2(4, 5))
        let s = seed(vm, [a, b, c])
        vm.selectSketchEntitiesInOrder([a.id, b.id])
        vm.beginRotateTool()
        XCTAssertEqual(vm.mode, .rotatingAroundAxis)
        var state = try XCTUnwrap(vm.rotateAxisState)
        XCTAssertFalse(state.hasAxis, "collinear picks have no usable axis")
        XCTAssertEqual(state.sketchBaselines.first?.ids, [a.id, b.id])
        vm.setRotateAngle(30) // ignored until an axis exists
        XCTAssertEqual(try sketch(vm, s.id), s)

        // Tap the unselected line: it becomes the axis and the picks preview.
        vm.handle(.tap(ray: down(SIMD2(2, 5))))
        state = try XCTUnwrap(vm.rotateAxisState)
        XCTAssertTrue(state.hasAxis)
        XCTAssertEqual(state.axisEntityID, c.id)
        vm.setRotateAngle(90)
        XCTAssertEqual(vm.session.document.sketches.count, 2, "picks tilted off the plane preview as a split")
        let depth = vm.session.undoStack.undoCommands.count
        vm.commitRotateAxis()
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)
        XCTAssertEqual(vm.session.document.sketches.count, 2)
        vm.undo()
        XCTAssertEqual(vm.session.document.sketches.count, 1)
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testBeginRotateToolWithNoAxisAcceptsAWorldAxis() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(1, 1), SIMD2(4, 1))
        let b = line(SIMD2(6, 1), SIMD2(9, 1))
        let s = seed(vm, [a, b])
        vm.selectSketchEntitiesInOrder([a.id, b.id])
        vm.beginRotateTool()
        XCTAssertFalse(try XCTUnwrap(vm.rotateAxisState).hasAxis)
        vm.setRotateWorldAxis(.x)
        XCTAssertTrue(try XCTUnwrap(vm.rotateAxisState).hasAxis)
        vm.setRotateAngle(90)
        XCTAssertNotEqual(try sketch(vm, s.id).plane, s.plane, "the whole sketch turns with its frame")
        vm.cancelRotateAxis()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    // MARK: Copy badge on sketch selections

    func testCopyOnGizmoMoveAddsMovedCopiesAndLeavesTheOriginals() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(0, 0), SIMD2(4, 0))
        let b = line(SIMD2(0, 3), SIMD2(4, 3))
        let s = seed(vm, [a, b])
        vm.selectedSketchEntityIDs = [a.id]
        vm.copyOnDrag = true
        let depth = vm.session.undoStack.undoCommands.count
        vm.beginMove()
        vm.updateMove(delta: SIMD3(0, 0, -5)) // +5 in sketch v
        vm.endMove()
        let after = try sketch(vm, s.id)
        XCTAssertEqual(after.entities.count, 3)
        XCTAssertEqual(Array(after.entities.prefix(2)), s.entities, "originals untouched")
        guard case let .line(copyID, p, q) = try XCTUnwrap(after.entities.last) else { return XCTFail() }
        XCTAssertNotEqual(copyID, a.id)
        XCTAssertEqual(simd_distance(p, SIMD2(0, 5)), 0, accuracy: 1e-9)
        XCTAssertEqual(simd_distance(q, SIMD2(4, 5)), 0, accuracy: 1e-9)
        XCTAssertEqual(vm.selectedSketchEntityIDs, [copyID])
        XCTAssertTrue(vm.copyOnDrag, "Copy stays on after the drag")
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)
        vm.undo()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testCopyStaysOnForSketchShapesAcrossTwoDragsThenOffOnDeselect() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(0, 0), SIMD2(4, 0))
        let b = line(SIMD2(0, 3), SIMD2(4, 3))
        let s = seed(vm, [a, b])
        vm.selectedSketchEntityIDs = [a.id]
        vm.copyOnDrag = true
        for _ in 0..<2 {
            vm.beginMove()
            vm.updateMove(delta: SIMD3(0, 0, -5))
            vm.endMove()
        }
        XCTAssertEqual(try sketch(vm, s.id).entities.count, 4, "each drag adds a copy")
        XCTAssertTrue(vm.copyOnDrag)
        XCTAssertFalse(vm.selectedSketchEntityIDs.contains(a.id))
        vm.selectedSketchEntityIDs = []
        XCTAssertFalse(vm.copyOnDrag, "nothing copyable is selected")
    }

    func testASketchDragThatMovesNothingLeavesNoCopy() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(0, 0), SIMD2(4, 0))
        let s = seed(vm, [a, line(SIMD2(0, 3), SIMD2(4, 3))])
        vm.selectedSketchEntityIDs = [a.id]
        vm.copyOnDrag = true
        let depth = vm.session.undoStack.undoCommands.count
        vm.beginMove()
        vm.updateMove(delta: SIMD3(0, 0, -5))
        vm.updateMove(delta: .zero)
        vm.endMove()
        XCTAssertEqual(try sketch(vm, s.id), s)
        XCTAssertEqual(vm.selectedSketchEntityIDs, [a.id])
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth)
    }

    func testCopyOnGizmoMoveOfAWholeSketchAddsANewSketch() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.selectedSketchEntityIDs = Set(s.entities.map(\.id))
        vm.copyOnDrag = true
        vm.beginMove()
        vm.updateMove(delta: SIMD3(6, 0, 0))
        vm.endMove()
        XCTAssertEqual(vm.session.document.sketches.count, 2)
        XCTAssertEqual(try sketch(vm, s.id), s, "the original sketch is untouched")
        let copy = try XCTUnwrap(vm.session.document.sketches.first { $0.id != s.id })
        XCTAssertEqual(copy.entities.count, 4)
        XCTAssertTrue(Set(copy.entities.map(\.id)).isDisjoint(with: s.entities.map(\.id)), "new entity ids")
        XCTAssertEqual(simd_distance(copy.plane.origin, SIMD3(6, 0, 0)), 0, accuracy: 1e-9)
        vm.undo()
        XCTAssertEqual(vm.session.document.sketches.count, 1)
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testCopyOnRotateAroundAxisCommitsACopyAndKeepsTheOriginals() throws {
        let (vm, _) = try makeViewModel()
        let (s, axis, arm) = hingeSketch(vm)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        vm.beginRotateTool()
        XCTAssertTrue(vm.isRotatingModelSketches)
        vm.copyOnDrag = true
        vm.setRotateAngle(90)
        XCTAssertEqual(try sketch(vm, s.id), s, "the preview leaves the originals in place")
        XCTAssertEqual(vm.session.document.sketches.count, 2, "the preview shows the copy")
        let depth = vm.session.undoStack.undoCommands.count
        vm.commitRotateAxis()
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)
        XCTAssertEqual(vm.session.document.sketches.count, 2)
        XCTAssertEqual(try sketch(vm, s.id), s)
        let copy = try XCTUnwrap(vm.session.document.sketches.first { $0.id != s.id })
        XCTAssertNotEqual(copy.entities.first?.id, arm.id)
        XCTAssertFalse(vm.copyOnDrag)
        vm.undo()
        XCTAssertEqual(vm.session.document.sketches.count, 1)
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testRotateCopyKeepsItsIdsAcrossPreviewsAndStaysInPlaneSketches() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(1, 1), SIMD2(4, 1))
        let b = line(SIMD2(6, 1), SIMD2(9, 1))
        let c = line(SIMD2(0, 8), SIMD2(3, 8))
        let s = seed(vm, [a, b, c])
        vm.selectSketchEntitiesInOrder([a.id, b.id])
        vm.beginRotateTool()
        vm.setRotateWorldAxis(.y) // the ground's normal: an in-plane turn
        vm.copyOnDrag = true

        // Tilting about X previews the copy as a new sketch...
        vm.setRotateWorldAxis(.x)
        vm.setRotateAngle(30)
        let first = try XCTUnwrap(vm.session.document.sketches.first { $0.id != s.id })
        vm.setRotateAngle(60)
        let second = try XCTUnwrap(vm.session.document.sketches.first { $0.id != s.id })
        XCTAssertEqual(vm.session.document.sketches.count, 2, "one preview sketch, not one per step")
        XCTAssertEqual(first.id, second.id, "the preview keeps one identity")
        XCTAssertEqual(first.entities.map(\.id), second.entities.map(\.id), "copy ids are stable")
        XCTAssertEqual(try sketch(vm, s.id), s, "originals untouched while previewing")

        // ...while an in-plane turn adds the copies to the same sketch.
        vm.setRotateWorldAxis(.y)
        vm.setRotateAngle(90)
        XCTAssertEqual(vm.session.document.sketches.count, 1)
        vm.commitRotateAxis()
        let after = try sketch(vm, s.id)
        XCTAssertEqual(after.entities.count, 5)
        XCTAssertEqual(Array(after.entities.prefix(3)), s.entities)
        vm.undo()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testACopyKeepsOnlyTheConstraintsWhollyInsideItRemapped() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(1, 1), SIMD2(4, 1))
        let b = line(SIMD2(6, 1), SIMD2(9, 1))
        let c = line(SIMD2(0, 8), SIMD2(3, 8))
        var source = Sketch(name: "S", plane: .ground, entities: [a, b, c])
        source.constraints = [
            SketchConstraint(kind: .horizontal, refs: [ConstraintRef(entityID: a.id, role: .whole)]),
            SketchConstraint(kind: .parallel, refs: [ConstraintRef(entityID: a.id, role: .whole),
                                                     ConstraintRef(entityID: c.id, role: .whole)]),
        ]
        vm.session.perform(AddSketchCommand(sketch: source))
        vm.selectSketchEntitiesInOrder([a.id, b.id])
        vm.beginRotateTool()
        vm.setRotateWorldAxis(.x) // tilts: the copy is a sketch of its own
        vm.copyOnDrag = true
        vm.setRotateAngle(30)
        vm.commitRotateAxis()
        let copy = try XCTUnwrap(vm.session.document.sketches.first { $0.id != source.id })
        XCTAssertEqual(copy.entities.count, 2)
        let copyOfA = try XCTUnwrap(copy.entities.first).id
        XCTAssertNotEqual(copyOfA, a.id)
        XCTAssertEqual(copy.constraints.map(\.kind), [.horizontal], "the one reaching c is dropped")
        XCTAssertEqual(copy.constraints.first?.refs.map(\.entityID), [copyOfA])
        XCTAssertEqual(try sketch(vm, source.id).constraints, source.constraints)
    }

    func testWorldAxisTurnsTheOldAxisLineWithTheRest() throws {
        let (vm, _) = try makeViewModel()
        let (s, axis, arm) = hingeSketch(vm)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        vm.beginRotateTool()
        XCTAssertEqual(vm.rotateAxisState?.axisEntityID, axis.id)
        XCTAssertEqual(vm.rotateAxisState?.sketchBaselines.first?.ids, [arm.id])
        vm.setRotateWorldAxis(.y)
        let state = try XCTUnwrap(vm.rotateAxisState)
        XCTAssertNil(state.axisEntityID)
        XCTAssertEqual(state.sketchBaselines.first?.ids, [axis.id, arm.id], "the old axis line turns too")
        vm.setRotateAngle(90)
        XCTAssertNotEqual(try sketch(vm, s.id).plane, s.plane,
                          "with the axis line back in, the whole sketch turns on its frame")
        vm.cancelRotateAxis()
        XCTAssertEqual(try sketch(vm, s.id), s)
    }

    func testTiltedCopyRemapsInsideConstraintsAndDimensionsOnly() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(1, 1), SIMD2(4, 1))
        let b = line(SIMD2(1, 3), SIMD2(4, 3))
        let c = line(SIMD2(0, 8), SIMD2(3, 8))
        var source = Sketch(name: "S", plane: .ground, entities: [a, b, c])
        source.constraints = [
            SketchConstraint(kind: .horizontal, refs: [ConstraintRef(entityID: a.id, role: .whole)]),
            SketchConstraint(kind: .parallel, refs: [ConstraintRef(entityID: a.id, role: .whole),
                                                     ConstraintRef(entityID: c.id, role: .whole)]),
        ]
        source.dimensions = [SketchDimension(kind: .distance, refs: [
            .init(entityID: b.id, role: .endpointA), .init(entityID: b.id, role: .endpointB)], value: 3)]
        vm.session.perform(AddSketchCommand(sketch: source))
        vm.selectSketchEntitiesInOrder([a.id, b.id])
        vm.beginRotateTool()
        vm.setRotateWorldAxis(.x)
        vm.copyOnDrag = true
        vm.setRotateAngle(90)
        vm.commitRotateAxis()
        XCTAssertEqual(try sketch(vm, source.id), source, "originals untouched")
        let copy = try XCTUnwrap(vm.session.document.sketches.first { $0.id != source.id })
        let copyIDs = Set(copy.entities.map(\.id))
        XCTAssertEqual(copyIDs.count, 2)
        XCTAssertTrue(copyIDs.isDisjoint(with: [a.id, b.id, c.id]))
        XCTAssertEqual(copy.constraints.map(\.kind), [.horizontal], "only constraints wholly inside the copy")
        XCTAssertTrue(copy.constraints.allSatisfy { $0.refs.allSatisfy { copyIDs.contains($0.entityID) } })
        XCTAssertEqual(copy.dimensions.count, 1)
        XCTAssertTrue(copy.dimensions[0].refs.allSatisfy { copyIDs.contains($0.entityID) })
        vm.undo()
        XCTAssertEqual(vm.session.document.sketches.count, 1)
        XCTAssertEqual(try sketch(vm, source.id), source)
    }

    func testARefusedRotateCopySwitchesCopyOff() throws {
        let (vm, _) = try makeViewModel()
        let rect = SketchEntity.rect(id: UUID(), min: SIMD2(1, 1), max: SIMD2(4, 3))
        let other = line(SIMD2(0, 8), SIMD2(3, 8))
        let s = seed(vm, [rect, other])
        vm.selectSketchEntitiesInOrder([rect.id])
        vm.beginRotateTool()
        vm.setRotateWorldAxis(.y) // in-plane: a rectangle copy is refused
        vm.copyOnDrag = true
        vm.setRotateAngle(30)
        vm.commitRotateAxis()
        XCTAssertEqual(try sketch(vm, s.id), s, "nothing committed")
        XCTAssertFalse(vm.copyOnDrag, "no tool is left to show the badge")
    }

    func testEachCopyDragGetsFreshEntityIDs() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(0, 0), SIMD2(4, 0))
        let s = seed(vm, [a, line(SIMD2(0, 8), SIMD2(4, 8))])
        var copyIDs: [UUID] = []
        for step in 1...2 {
            vm.selectedSketchEntityIDs = [a.id]
            vm.copyOnDrag = true
            vm.beginMove()
            vm.updateMove(delta: SIMD3(0, 0, -Float(step) * 3))
            vm.endMove()
            let ids = Set(try sketch(vm, s.id).entities.map(\.id))
            XCTAssertEqual(ids.count, 2 + step, "every copy has its own id")
            copyIDs.append(try XCTUnwrap(try sketch(vm, s.id).entities.last?.id))
        }
        XCTAssertNotEqual(copyIDs[0], copyIDs[1])
    }

    func testCopyBadgeIsAvailableWhileRotatingSketchEntities() throws {
        let (vm, _) = try makeViewModel()
        let (_, axis, arm) = hingeSketch(vm)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        XCTAssertNotNil(vm.gizmoOrigin, "the Move gizmo's badges show on a sketch selection")
        vm.beginRotateTool()
        XCTAssertTrue(vm.isRotatingModelSketches, "the Copy badge stays up while Rotate is open on sketches")
    }

    func testCancellingASketchRotateOrMoveSwitchesCopyOff() throws {
        let (vm, _) = try makeViewModel()
        let (s, axis, arm) = hingeSketch(vm)
        vm.selectSketchEntitiesInOrder([axis.id, arm.id])
        vm.beginRotateTool()
        vm.copyOnDrag = true
        vm.setRotateAngle(90)
        vm.cancelRotateTool()
        XCTAssertFalse(vm.copyOnDrag, "Copy can't outlive its hidden badge")
        XCTAssertEqual(vm.session.document.sketches.count, 1)
        XCTAssertEqual(try sketch(vm, s.id), s)

        vm.selectSketchEntitiesInOrder([arm.id])
        vm.beginMoveTool()
        vm.copyOnDrag = true
        vm.cancelMoveTool()
        XCTAssertFalse(vm.copyOnDrag)
        vm.selectSketchEntitiesInOrder([arm.id])
        vm.beginMoveTool()
        vm.copyOnDrag = true
        vm.selectedSketchEntityIDs = [] // deselecting also ends the tool
        XCTAssertFalse(vm.copyOnDrag)
    }

    func testWholeSketchCopyKeepsSplineDesignsAndDisconnectedCorners() throws {
        let (vm, _) = try makeViewModel()
        let a = line(SIMD2(0, 0), SIMD2(4, 0))
        let b = line(SIMD2(4, 0), SIMD2(4, 3))
        let spline = SketchEntity.spline(id: UUID(), points: [SIMD2(0, 5), SIMD2(2, 7), SIMD2(4, 5)], closed: false)
        var source = Sketch(name: "S", plane: .ground, entities: [a, b, spline])
        source.splineDesigns[spline.id] = SplineDesign(
            type: .fit, points: [SIMD2(0, 5), SIMD2(2, 7), SIMD2(4, 5)], closed: false)
        source.disconnectedEndpoints = [ConstraintRef(entityID: a.id, role: .endpointB)]
        vm.session.perform(AddSketchCommand(sketch: source))
        vm.selectedSketchEntityIDs = Set(source.entities.map(\.id))
        vm.copyOnDrag = true
        vm.beginMove()
        vm.updateMove(delta: SIMD3(10, 0, 0))
        vm.endMove()
        let copy = try XCTUnwrap(vm.session.document.sketches.first { $0.id != source.id })
        let copiedSpline = try XCTUnwrap(copy.entities.first { if case .spline = $0 { return true }; return false })
        XCTAssertEqual(copy.splineDesigns[copiedSpline.id], source.splineDesigns[spline.id])
        XCTAssertEqual(copy.disconnectedEndpoints.count, 1)
        XCTAssertTrue(copy.entities.contains { $0.id == copy.disconnectedEndpoints[0].entityID })
    }

    func testNormalToSketchCutsOnTheSideTheCameraIsOn() throws {
        let settings = AppSettings.shared
        let saved = (settings.flatSketchView, settings.sketchHidesFront)
        defer { settings.flatSketchView = saved.0; settings.sketchHidesFront = saved.1 }
        settings.flatSketchView = true
        settings.sketchHidesFront = true
        let (vm, camera) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        camera.eye = SIMD3(0, 10, 0)
        vm.openItemSketch(s.id)
        XCTAssertEqual(vm.sketchKeptNormal, SIMD3(0, -1, 0))
        vm.sketchCameraMoved(offAxisDegrees: 0)
        vm.sketchCameraMoved(offAxisDegrees: 60)
        camera.eye = SIMD3(0, -10, 0) // orbited round underneath
        vm.lookAtSketch()
        XCTAssertEqual(vm.sketchKeptNormal, SIMD3(0, 1, 0))
    }

    // MARK: Arrow outline

    func testPullArrowOutline2DIsTheExtrudeArrowFlat() {
        let outline = GizmoSlab.pullArrowOutline2D(
            centre: CGPoint(x: 100, y: 50), direction: CGVector(dx: 1, dy: 0), length: 60)
        XCTAssertEqual(outline.count, 10)
        XCTAssertEqual(outline.map(\.x).max()!, 130, accuracy: 1e-9)
        XCTAssertEqual(outline.map(\.x).min()!, 70, accuracy: 1e-9)
        // Symmetric about the axis and about the centre.
        for p in outline {
            XCTAssertTrue(outline.contains { abs($0.x - p.x) < 1e-9 && abs($0.y - (100 - p.y)) < 1e-9 })
            XCTAssertTrue(outline.contains { abs($0.x - (200 - p.x)) < 1e-9 && abs($0.y - p.y) < 1e-9 })
        }
        let scale = 60 / CGFloat(GizmoSlab.pullArrowLength)
        XCTAssertEqual(outline.map(\.y).max()! - 50, CGFloat(GizmoSlab.pullArrowHeadHalf) * scale, accuracy: 1e-9)
        // Rotated: the same length along the direction.
        let diag = GizmoSlab.pullArrowOutline2D(
            centre: .zero, direction: CGVector(dx: 3, dy: 4), length: 60)
        XCTAssertEqual(hypot(diag[0].x - diag[5].x, diag[0].y - diag[5].y), 60, accuracy: 1e-9)
    }
}
