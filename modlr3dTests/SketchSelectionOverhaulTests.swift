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
        // Landing head-on brings the flat view; leaving the sketch restores.
        vm.sketchCameraMoved(offAxisDegrees: 0)
        XCTAssertTrue(vm.orthographicEnabled)
        vm.exitSketch()
        XCTAssertFalse(vm.orthographicEnabled)
        // A normal entry (the camera flies head-on) still goes flat at once.
        vm.openItemSketch(s.id)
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

    func testExitWithWholeShapeStaysIdleWithTheSelection() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.mode = .sketching(s.id, tool: nil)
        vm.handle(.tap(ray: oblique(SIMD2(2, 1.5))))
        vm.exitSketch()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(vm.selectedSketchEntityIDs, Set(s.entities.map(\.id)))
        XCTAssertTrue(vm.hasModelSketchSelection)
    }

    func testExitWithNothingSelectedIsPlain() throws {
        let (vm, _) = try makeViewModel()
        let s = seed(vm, square(0, 0, 4, 3))
        vm.openItemSketch(s.id)
        vm.exitSketch()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty)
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
