import XCTest
import SwiftData
import simd
@testable import modlr3d

/// Line/Arc armed on sketch entry, and the violet axis guides (reference
/// points and grid lines) for the drawing tools other than Line and Spline.
@MainActor
final class SketchAxisGuideSnapTests: XCTestCase {
    private typealias VM = EditorViewModel
    private static var retained: [EditorViewModel] = []
    private var priorGrid = true
    private var priorGuidelines = true

    override func setUp() {
        super.setUp()
        priorGrid = AppSettings.shared.snapToGrid
        priorGuidelines = AppSettings.shared.snapToSketchGuidelines
    }

    override func tearDown() {
        AppSettings.shared.snapToGrid = priorGrid
        AppSettings.shared.snapToSketchGuidelines = priorGuidelines
        super.tearDown()
    }

    private func model(tool: SketchTool?) throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Axis guides")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        vm.startSketch(tool: tool)
        vm.handle(.tap(ray: Ray(origin: SIMD3(50, 10, 50), direction: SIMD3(0, -1, 0))))
        return vm
    }

    private func ray(_ vm: EditorViewModel, _ p: SIMD2<Double>) -> Ray {
        let plane = vm.activeSketch!.plane
        return Ray(origin: SIMD3<Float>(plane.toWorld(p) + plane.normal * 10),
                   direction: SIMD3<Float>(-plane.normal))
    }

    private func drag(_ vm: EditorViewModel, _ a: SIMD2<Double>, _ b: SIMD2<Double>,
                      check: (() -> Void)? = nil) {
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, a)))
        vm.updateSketchStroke(ray: ray(vm, (a + b) / 2))
        vm.updateSketchStroke(ray: ray(vm, b))
        check?()
        vm.endSketchStroke(ray: ray(vm, b))
    }

    // MARK: - Entry arms Line/Arc

    func testNewSketchFromSketchButtonArmsLine() throws {
        let vm = try model(tool: nil)
        XCTAssertEqual(vm.mode.sketchTool, .line)
        XCTAssertNotEqual(vm.lineArcMode, .arc)
    }

    func testReopenArmsOnlyWhenAsked() throws {
        AppSettings.shared.snapToGrid = false
        let vm = try model(tool: .circle)
        drag(vm, SIMD2(0, 0), SIMD2(3, 0))
        let id = try XCTUnwrap(vm.activeSketch?.id)
        vm.finishSketch()
        XCTAssertFalse(vm.mode.isSketching)
        // Double-tap reopen arms Line/Arc.
        vm.openItemSketch(id, arming: .line)
        XCTAssertEqual(vm.mode.sketchTool, .line)
        // The Items row (select-all + move gizmo) and dimension/constraint
        // entries stay unarmed.
        vm.finishSketch()
        vm.selectItemSketch(id)
        XCTAssertTrue(vm.mode.isSketching)
        XCTAssertNil(vm.mode.sketchTool)
        vm.finishSketch()
        vm.openItemSketch(id)
        XCTAssertNil(vm.mode.sketchTool)
    }

    // MARK: - Reference points

    func testSketchReferencePointsCoverKeyPointsAndSkipExcluded() {
        let line = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(4, 0))
        let rect = SketchEntity.rect(id: UUID(), min: SIMD2(1, 1), max: SIMD2(3, 2))
        let circle = SketchEntity.circle(id: UUID(), center: SIMD2(7, 7), radius: 1)
        let sketch = Sketch(plane: .ground, entities: [line, rect, circle])
        let points = VM.sketchReferencePoints(in: sketch, excluding: [circle.id])
        for expected in [SIMD2<Double>(0, 0), SIMD2(4, 0), SIMD2(1, 1), SIMD2(3, 1),
                         SIMD2(3, 2), SIMD2(1, 2)] {
            XCTAssertTrue(points.contains(expected), "missing \(expected)")
        }
        XCTAssertFalse(points.contains(SIMD2(7, 7)))
        XCTAssertTrue(VM.sketchReferencePoints(in: sketch).contains(SIMD2(7, 7)))
    }

    // MARK: - Drawing strokes

    func testRectangleCornerCatchesReferenceAxisAndCommitsIt() throws {
        AppSettings.shared.snapToGrid = false
        AppSettings.shared.snapToSketchGuidelines = true
        let vm = try model(tool: .rect)
        drag(vm, SIMD2(0, 0), SIMD2(10, 10))
        drag(vm, SIMD2(20, 0), SIMD2(30, 10.05)) {
            XCTAssertTrue(vm.activeGuides.contains { $0.kind == .horizontal })
        }
        XCTAssertTrue(vm.activeGuides.isEmpty)
        let rects = vm.activeSketch!.entities.compactMap { entity -> SIMD2<Double>? in
            if case let .rect(_, _, hi) = entity { return hi }
            return nil
        }
        XCTAssertEqual(rects.count, 2)
        let corner = try XCTUnwrap(rects.last)
        XCTAssertEqual(corner.x, 30, accuracy: 1e-9)
        XCTAssertEqual(corner.y, 10, accuracy: 1e-9)
    }

    func testCircleEdgeCatchesGridLine() throws {
        AppSettings.shared.snapToGrid = true
        AppSettings.shared.snapToSketchGuidelines = false
        let vm = try model(tool: .circle)
        let g = vm.gridSpacingMM
        let end = SIMD2(3.1 * g, 1.45 * g)
        drag(vm, SIMD2(0, 0), end) {
            XCTAssertEqual(vm.activeGuides.count, 1)
            XCTAssertEqual(vm.activeGuides.first?.kind, .vertical)
        }
        XCTAssertTrue(vm.activeGuides.isEmpty)
        guard case let .circle(_, center, radius)? = vm.activeSketch?.entities.first else {
            return XCTFail("no circle")
        }
        XCTAssertEqual(simd_length(center), 0, accuracy: 1e-9)
        XCTAssertEqual(radius, simd_length(SIMD2(3 * g, 1.45 * g)), accuracy: 1e-5)
    }
}
