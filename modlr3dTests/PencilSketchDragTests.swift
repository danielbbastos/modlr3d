//
//  PencilSketchDragTests.swift
//  modlr3dTests
//
//  An Apple Pencil drag in body mode starts a sketch on the plane under the
//  pen and draws at once, without moving the camera; finger drags don't.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class PencilSketchDragTests: XCTestCase {
    private static var retained: [AnyObject] = []

    private final class SpyCamera: ViewportCameraControl {
        var worldUnitsPerPoint = 0.05
        var headOnMoves = 0
        func fitScene() {}
        func moveCameraHeadOn(to plane: SketchPlane) { headOnMoves += 1 }
        func animateToStandardView(_ view: StandardView) {}
        func setProjection(orthographic: Bool) {}
        func fitTo(bounds: (min: SIMD3<Float>, max: SIMD3<Float>)) {}
        func worldToScreenPoint(_ world: SIMD3<Double>) -> CGPoint? { nil }
        func offAxisDegrees(to plane: SketchPlane) -> Double { 0 }
        func orientationCubeLabels() -> [OrientationCube.FaceLabel] { [] }
        func gizmoWorldScale(at origin: SIMD3<Float>) -> Float { 1 }
    }

    private func makeViewModel() throws -> (EditorViewModel, SpyCamera) {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Pencil sketch drag")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        let camera = SpyCamera()
        vm.cameraControl = camera
        Self.retained.append(vm)
        Self.retained.append(camera)
        return (vm, camera)
    }

    private func down(at x: Float, _ z: Float, from y: Float = 20) -> Ray {
        Ray(origin: SIMD3(x, y, z), direction: SIMD3(0, -1, 0))
    }

    func testPencilDragOnEmptyGridStartsASketchAndDrawsWithoutMovingTheCamera() throws {
        let (vm, camera) = try makeViewModel()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.beginSketchFromPencilDrag(ray: down(at: 5, 5), isPencil: true))
        guard case .sketching(_, .line) = vm.mode else { return XCTFail("expected Line/Arc armed, got \(vm.mode)") }
        XCTAssertEqual(camera.headOnMoves, 0, "the camera must stay put under the pen")
        let plane = try XCTUnwrap(vm.activeSketch?.plane)
        XCTAssertEqual(abs(plane.normal.y), 1, accuracy: 1e-9)

        // The same drag draws: update and end route to the stroke.
        vm.updateSketchStroke(ray: down(at: 15, 5))
        vm.endSketchStroke(ray: down(at: 15, 5))
        let entities = try XCTUnwrap(vm.activeSketch?.entities)
        XCTAssertFalse(entities.isEmpty, "the drag should draw")
        let ends = entities.flatMap { SketchHitTester.modelPoints(of: $0).map { plane.toWorld($0.point) } }
        XCTAssertTrue(ends.contains { simd_distance($0, SIMD3(5, 0, 5)) < 0.05 },
                      "the stroke starts under the pen: \(ends)")
        guard case .sketching = vm.mode else { return XCTFail("stays in sketch mode") }
    }

    func testFingerDragInIdleIsNotASketch() throws {
        let (vm, camera) = try makeViewModel()
        XCTAssertFalse(vm.beginSketchFromPencilDrag(ray: down(at: 5, 5), isPencil: false))
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(camera.headOnMoves, 0)
    }

    func testPencilDragOnAPlanarFaceSketchesOnTheFace() throws {
        let (vm, camera) = try makeViewModel()
        var document = vm.session.document
        var transform = Transform3D.identity
        transform.translation = SIMD3(0, 0, 0)
        let body = Body(name: "Box", transform: transform,
                        euclidMesh: .primitive(.box(width: 4, depth: 4, height: 4)),
                        revision: document.nextRevision())
        vm.session.perform(AddBodyCommand(body: body))
        let top = Double(body.render.positions.map(\.y).max() ?? 0)

        XCTAssertTrue(vm.beginSketchFromPencilDrag(ray: down(at: 0.3, 0.3), isPencil: true))
        let plane = try XCTUnwrap(vm.activeSketch?.plane)
        XCTAssertEqual(plane.normal.y, 1, accuracy: 1e-6)
        XCTAssertEqual(plane.origin.y, top, accuracy: 1e-4, "the sketch lies on the top face")
        XCTAssertEqual(camera.headOnMoves, 0)
    }

    func testPencilDragDoesNotStartASketchWhileAToolIsActive() throws {
        let (vm, _) = try makeViewModel()
        vm.startSketch(tool: .line)
        vm.handle(.tap(ray: down(at: 50, 50)))
        let before = vm.mode
        XCTAssertFalse(vm.beginSketchFromPencilDrag(ray: down(at: 5, 5), isPencil: true))
        XCTAssertEqual(vm.mode, before)
    }
}
