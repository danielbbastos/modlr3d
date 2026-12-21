import XCTest
import SwiftData
import simd
@testable import modlr3d

/// The body-mode Sketch button enters a sketch at once (no plane picker),
/// and the sketch rail's Construct is a mode: drawn geometry arrives as
/// construction in the same undo step while it is on.
@MainActor
final class SketchEntryConstructModeTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Sketch entry / construct mode")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        let saved = vm.autoConstrainSettings
        addTeardownBlock { @MainActor in vm.autoConstrainSettings = saved }
        vm.autoConstrainSettings.enabled = false
        return vm
    }

    private func ray(_ vm: EditorViewModel, _ point: SIMD2<Double>) -> Ray {
        let plane = vm.activeSketch!.plane
        return Ray(origin: SIMD3<Float>(plane.toWorld(point) + plane.normal * 10),
                   direction: SIMD3<Float>(-plane.normal))
    }

    private func stroke(_ vm: EditorViewModel, from a: SIMD2<Double>, to b: SIMD2<Double>) {
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, a)))
        vm.updateSketchStroke(ray: ray(vm, (a + b) / 2))
        vm.updateSketchStroke(ray: ray(vm, b))
        vm.endSketchStroke(ray: ray(vm, b))
    }

    // MARK: - Sketch entry

    func testSketchFromIdleStartsOnGridPlaneWithLineArmed() throws {
        let vm = try makeViewModel()
        vm.startSketch(tool: nil)
        guard case .sketching(_, tool: .line) = vm.mode else {
            return XCTFail("Expected sketching with Line armed, got \(vm.mode)")
        }
        let sketch = try XCTUnwrap(vm.activeSketch)
        XCTAssertTrue(sketch.plane.isCoincident(with: vm.workPlane ?? vm.gridPosition.plane))
    }

    func testSketchWithConstructionPlaneSelectedStartsOnThatPlane() throws {
        let vm = try makeViewModel()
        let plane = ConstructionPlane(plane: .offsetGround(y: 5), size: 20)
        vm.session.perform(AddConstructionPlaneCommand(plane: plane))
        vm.selectItemPlane(plane.id)
        vm.startSketch(tool: nil)
        guard case .sketching(_, tool: .line) = vm.mode else {
            return XCTFail("Expected sketching, got \(vm.mode)")
        }
        XCTAssertTrue(try XCTUnwrap(vm.activeSketch).plane.isCoincident(with: plane.plane))
    }

    // MARK: - Construct mode

    func testConstructModeOnCommitsDrawnLineAndRectAsConstructionInOneStep() throws {
        let vm = try makeViewModel()
        vm.startSketch(tool: .line)
        vm.toggleSketchConstructionMode()
        XCTAssertTrue(vm.sketchConstructionMode)

        var depth = vm.session.undoStack.undoCommands.count
        stroke(vm, from: SIMD2(0, 0), to: SIMD2(20, 0))
        var sketch = try XCTUnwrap(vm.activeSketch)
        XCTAssertEqual(sketch.entities.count, 1)
        XCTAssertTrue(sketch.entities.allSatisfy { sketch.isConstruction($0.id) })
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)

        vm.startSketch(tool: .rect)
        depth = vm.session.undoStack.undoCommands.count
        stroke(vm, from: SIMD2(30, 30), to: SIMD2(50, 45))
        sketch = try XCTUnwrap(vm.activeSketch)
        XCTAssertGreaterThan(sketch.entities.count, 1)
        XCTAssertTrue(sketch.entities.allSatisfy { sketch.isConstruction($0.id) })
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)

        // One undo removes the rectangle and its construction flag together.
        vm.undo()
        sketch = try XCTUnwrap(vm.activeSketch)
        XCTAssertEqual(sketch.entities.count, 1)
    }

    func testConstructModeOffDrawsRegularGeometry() throws {
        let vm = try makeViewModel()
        vm.startSketch(tool: .line)
        XCTAssertFalse(vm.sketchConstructionMode)
        stroke(vm, from: SIMD2(0, 0), to: SIMD2(20, 0))
        let sketch = try XCTUnwrap(vm.activeSketch)
        XCTAssertEqual(sketch.entities.count, 1)
        XCTAssertFalse(sketch.isConstruction(sketch.entities[0].id))
    }

    func testToggleWithSelectionAppliesToSelectionInOneStep() throws {
        let vm = try makeViewModel()
        vm.startSketch(tool: .line)
        stroke(vm, from: SIMD2(0, 0), to: SIMD2(20, 0))
        let id = try XCTUnwrap(vm.activeSketch?.entities.first?.id)
        vm.selectedSketchEntityIDs = [id]
        let depth = vm.session.undoStack.undoCommands.count

        vm.toggleSketchConstructionMode()
        XCTAssertTrue(vm.sketchConstructionMode)
        XCTAssertTrue(try XCTUnwrap(vm.activeSketch).isConstruction(id))
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)

        vm.toggleSketchConstructionMode()
        XCTAssertFalse(vm.sketchConstructionMode)
        XCTAssertFalse(try XCTUnwrap(vm.activeSketch).isConstruction(id))
    }

    func testFinishSketchAndNewSketchResetConstructMode() throws {
        let vm = try makeViewModel()
        vm.startSketch(tool: nil)
        vm.toggleSketchConstructionMode()
        XCTAssertTrue(vm.sketchConstructionMode)
        vm.finishSketch()
        XCTAssertFalse(vm.sketchConstructionMode)

        vm.startSketch(tool: nil)
        vm.toggleSketchConstructionMode()
        vm.finishSketch()
        vm.sketchConstructionMode = true // stale state from elsewhere
        vm.startSketch(tool: nil)
        XCTAssertFalse(vm.sketchConstructionMode, "Entering a sketch starts with Construct off")
    }

    func testToggleOutsideSketchDoesNothing() throws {
        let vm = try makeViewModel()
        vm.toggleSketchConstructionMode()
        XCTAssertFalse(vm.sketchConstructionMode)
    }
}
