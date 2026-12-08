import XCTest
import SwiftData
import simd
@testable import modlr3d

/// Sketch drawing tools draw by drag only: a tap (finger or Pencil) never
/// places a point, an anchor/marker, or the first step of a shape.
@MainActor
final class DrawingToolTapTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Drawing tool taps")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func ray(_ vm: EditorViewModel, _ p: SIMD2<Double>) -> Ray {
        let plane = vm.activeSketch!.plane
        return Ray(origin: SIMD3<Float>(plane.toWorld(p) + plane.normal * 10),
                   direction: SIMD3<Float>(-plane.normal))
    }

    func testTapsWithEveryDrawingToolPlaceNothing() throws {
        let cases: [(SketchTool, RectangleType?, SplineType?)] = [
            (.line, nil, nil), (.arc, nil, nil),
            (.rect, .diagonal, nil), (.rect, .center, nil), (.rect, .threePoint, nil),
            (.circle, nil, nil), (.ellipse, nil, nil), (.polygon, nil, nil),
            (.spline, nil, .fit), (.spline, nil, .control),
        ]
        for (tool, rectType, splineType) in cases {
            let vm = try makeViewModel()
            vm.startSketch(tool: tool)
            // The first tap lands on the ground plane and opens the sketch.
            vm.handle(.tap(ray: Ray(origin: SIMD3(50, 10, 50), direction: SIMD3(0, -1, 0))))
            XCTAssertNotNil(vm.activeSketch, "\(tool)")
            if let rectType { vm.setRectangleType(rectType) }
            if let splineType { vm.setSplineType(splineType) }
            XCTAssertEqual(vm.mode.sketchTool, tool)
            let depth = vm.session.undoStack.undoCommands.count

            for p in [SIMD2<Double>(10, 10), SIMD2(20, 10), SIMD2(20, 20), SIMD2(10, 10)] {
                vm.handle(.tap(ray: ray(vm, p)))
            }
            // A hover afterwards has no anchor to rubber-band from.
            vm.updateLinePreview(ray: ray(vm, SIMD2(30, 30)))

            let label = "\(tool) \(rectType.map { "\($0)" } ?? "") \(splineType.map { "\($0)" } ?? "")"
            XCTAssertTrue(vm.activeSketch!.entities.isEmpty, label)
            XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth, label)
            XCTAssertNil(vm.pendingEntity, label)
            XCTAssertFalse(vm.hasPendingRectangle, label)
            XCTAssertEqual(vm.mode.sketchTool, tool, label)
        }
    }
}
