//
//  GizmoOptionsTests.swift
//  modlr3dTests
//
//  The pills under the move gizmo (placement), which readings the bottom
//  bar shows (`visibleSelectionReadings`), the folded bar's key reading,
//  and Measure's Bounds row.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class GizmoOptionsTests: XCTestCase {
    nonisolated(unsafe) private static var retainedViewModels: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Gizmo Options Test")
        context.insert(project)
        let viewModel = EditorViewModel(project: project, modelContext: context)
        Self.retainedViewModels.append(viewModel)
        return viewModel
    }

    @discardableResult
    private func addBox(to viewModel: EditorViewModel, at translation: SIMD3<Double>) -> Body {
        var transform = Transform3D.identity
        transform.translation = translation
        var document = viewModel.session.document
        let body = Body(
            name: "Box",
            transform: transform,
            euclidMesh: .primitive(.box(width: 2, depth: 2, height: 2)),
            revision: document.nextRevision()
        )
        viewModel.session.perform(AddBodyCommand(body: body))
        return body
    }

    // MARK: Pill placement

    func testPillsSitBelowTheGizmo() throws {
        let size = CGSize(width: 1000, height: 800)
        let unit = CGFloat(Renderer.gizmoViewFraction) * 400
        let p = try XCTUnwrap(GizmoOptionsOverlay.pillCenter(gizmo: CGPoint(x: 500, y: 300), viewSize: size))
        XCTAssertEqual(p.x, 500, accuracy: 1e-9)
        XCTAssertEqual(p.y, 300 + 1.15 * unit + 22, accuracy: 1e-6)
    }

    func testPillsFlipAboveNearTheBottom() throws {
        let size = CGSize(width: 1000, height: 800)
        let offset = 1.15 * CGFloat(Renderer.gizmoViewFraction) * 400 + 22
        let p = try XCTUnwrap(GizmoOptionsOverlay.pillCenter(gizmo: CGPoint(x: 500, y: 650), viewSize: size))
        XCTAssertEqual(p.y, 650 - offset, accuracy: 1e-6)
    }

    func testPillsStayOnScreenAndHideWithAnOffScreenGizmo() throws {
        let size = CGSize(width: 1000, height: 800)
        let left = try XCTUnwrap(GizmoOptionsOverlay.pillCenter(gizmo: CGPoint(x: 5, y: 300), viewSize: size))
        XCTAssertEqual(left.x, GizmoOptionsOverlay.halfRowWidth, accuracy: 1e-9)
        let right = try XCTUnwrap(GizmoOptionsOverlay.pillCenter(gizmo: CGPoint(x: 995, y: 300), viewSize: size))
        XCTAssertEqual(right.x, 1000 - GizmoOptionsOverlay.halfRowWidth, accuracy: 1e-9)
        let hint = try XCTUnwrap(GizmoOptionsOverlay.pillCenter(
            gizmo: CGPoint(x: 5, y: 300), viewSize: size, halfWidth: GizmoOptionsOverlay.halfHintWidth))
        XCTAssertEqual(hint.x, GizmoOptionsOverlay.halfHintWidth, accuracy: 1e-9)
        // Just off screen a handle can still be dragged: the pills stay, at the edge.
        let off = try XCTUnwrap(GizmoOptionsOverlay.pillCenter(gizmo: CGPoint(x: -40, y: 300), viewSize: size))
        XCTAssertEqual(off.x, GizmoOptionsOverlay.halfRowWidth, accuracy: 1e-9)
        let above = try XCTUnwrap(GizmoOptionsOverlay.pillCenter(gizmo: CGPoint(x: 500, y: -90), viewSize: size))
        XCTAssertEqual(above.y, GizmoOptionsOverlay.topKeepOut, accuracy: 1e-9)
        // No handle left on screen.
        XCTAssertNil(GizmoOptionsOverlay.pillCenter(gizmo: CGPoint(x: -200, y: 300), viewSize: size))
        XCTAssertNil(GizmoOptionsOverlay.pillCenter(gizmo: CGPoint(x: 500, y: 1000), viewSize: size))
    }

    // MARK: Key reading

    func testKeyReadingPrefersAPairDistanceThenValuesThenCounts() {
        typealias Row = EditorViewModel.MeasurementRow
        let edges = Row(label: "Edges", value: "2", rank: .count)
        let length = Row(label: "Total Length", value: "8 mm")
        let angle = Row(label: "Angle", value: "90°")
        let distance = Row(label: "Distance", value: "3 mm", rank: .pairDistance)
        XCTAssertEqual(Row.keyReading(of: [edges, length, angle, distance])?.label, "Distance")
        XCTAssertEqual(Row.keyReading(of: [edges, length, angle])?.label, "Total Length", "first value wins")
        XCTAssertEqual(Row.keyReading(of: [edges])?.label, "Edges")
        XCTAssertNil(Row.keyReading(of: []))
    }

    // MARK: Visible readings

    func testOneBodyShowsNoReadings() throws {
        let vm = try makeViewModel()
        let a = addBox(to: vm, at: .zero)
        vm.toggleSelection(of: a.id)
        XCTAssertFalse(vm.selectionMeasurements.isEmpty, "the full set is unchanged")
        XCTAssertEqual(vm.visibleSelectionReadings.map(\.label), [])
    }

    func testTwoBodiesShowOnlyTheirDistance() throws {
        let vm = try makeViewModel()
        let a = addBox(to: vm, at: .zero)
        let b = addBox(to: vm, at: SIMD3(10, 0, 0))
        vm.toggleSelection(of: a.id)
        vm.toggleSelection(of: b.id)
        let rows = vm.visibleSelectionReadings
        XCTAssertFalse(rows.isEmpty)
        XCTAssertTrue(rows.allSatisfy { $0.rank == .pairDistance }, "\(rows.map(\.label))")
        XCTAssertFalse(rows.contains { $0.label == "Selected" || $0.label == "Bounds" })

        // …and nothing while the gizmo is being dragged.
        vm.moveDragDelta = .zero
        XCTAssertTrue(vm.gizmoEntryOrDragActive)
        XCTAssertEqual(vm.visibleSelectionReadings.map(\.label), [])
        vm.moveDragDelta = nil
    }

    func testAFaceShowsItsRows() throws {
        let vm = try makeViewModel()
        _ = addBox(to: vm, at: .zero)
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 10, 0.3), direction: SIMD3(0, -1, 0))))
        guard case .faceSelected = vm.mode else { return XCTFail("a tap selects the top face") }
        let labels = vm.visibleSelectionReadings.map(\.label)
        XCTAssertTrue(labels.contains("Area"), "\(labels)")
        XCTAssertTrue(labels.contains("Perimeter"), "\(labels)")
    }

    /// Tapping away from an open angle or arrow field closes it, so the next
    /// face's readings are not held back by it.
    func testATapClosesTypedEntriesSoReadingsShow() throws {
        let vm = try makeViewModel()
        let a = addBox(to: vm, at: .zero)
        vm.toggleSelection(of: a.id)
        vm.beginAngleEntry(.yRing)
        XCTAssertTrue(vm.gizmoEntryOrDragActive)
        let topFace = Ray(origin: SIMD3(0, 10, 0.3), direction: SIMD3(0, -1, 0))
        vm.handle(.tap(ray: topFace))
        XCTAssertNil(vm.angleEntryPart)
        XCTAssertNil(vm.rotationOrbit)
        XCTAssertTrue(vm.visibleSelectionReadings.contains { $0.label == "Area" })

        vm.beginExtrudeArrowEdit()
        XCTAssertEqual(vm.visibleSelectionReadings.map(\.label), [])
        vm.cancelTool()
        XCTAssertFalse(vm.editingExtrudeArrow, "the field goes with its tool")
    }

    func testSketchShapesShowTheirRows() throws {
        let vm = try makeViewModel()
        let a = UUID()
        let sketch = Sketch(name: "S", plane: .ground, entities: [.line(id: a, a: SIMD2(0, 0), b: SIMD2(6, 0))])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        vm.selectedSketchEntityIDs = [a]
        XCTAssertEqual(vm.visibleSelectionReadings.first { $0.label == "Length" }?.value, "6.00 mm")
        vm.mode = .sketching(sketch.id, tool: nil)
        vm.selectedSketchEntityIDs = [a]
        XCTAssertEqual(vm.visibleSelectionReadings.first { $0.label == "Length" }?.value, "6.00 mm")
    }

    func testASelectedPlaneShowsNoReadings() throws {
        let vm = try makeViewModel()
        let plane = ConstructionPlane(plane: .offsetGround(y: 5), size: 20)
        vm.session.perform(AddConstructionPlaneCommand(plane: plane))
        vm.selectItemPlane(plane.id)
        XCTAssertFalse(vm.selectionMeasurements.isEmpty)
        XCTAssertEqual(vm.visibleSelectionReadings.map(\.label), [])
    }

    // MARK: Measure bounds

    func testMeasureBoundsForPickedBodies() throws {
        let vm = try makeViewModel()
        let a = addBox(to: vm, at: .zero)
        let b = addBox(to: vm, at: SIMD3(10, 0, 0))
        XCTAssertNil(vm.measureBounds)
        vm.measureItems = [MeasureItem.body(a), MeasureItem.body(b)]
        XCTAssertEqual(vm.measureBounds, "12.00 × 2.00 × 2.00 mm")
        vm.measureItems = [MeasureItem.point(.zero)]
        XCTAssertNil(vm.measureBounds, "not every pick is a body")
    }
}
