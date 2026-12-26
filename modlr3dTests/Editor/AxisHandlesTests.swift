//
//  AxisHandlesTests.swift
//  modlr3dTests
//
//  Construct ▸ Axis worked by hand: Perpendicular to Face at Point (one tap
//  gives the face and the point, the point drags anywhere), Through 2 Points
//  (snap points only, dragged between them), Through 2 Planes and Automatic
//  (parallel faces refused, the axis centred by its faces), notices for a
//  face or edge of the wrong kind, the suggested and typed lengths, and how
//  the axes are drawn.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class AxisHandlesTests: XCTestCase {

    private static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Axis Handles")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// A 10 mm cube spanning 35…45, 0…10, −5…5 by default (off the origin tiles).
    @discardableResult
    private func addBox(_ vm: EditorViewModel, centre: SIMD3<Double> = SIMD3(40, 5, 0)) throws -> BodyID {
        let probe = try XCTUnwrap(STEPKit.body(
            from: try XCTUnwrap(OCCTKernel.primitiveShape(
                .box(width: 10, depth: 10, height: 10), placement: .identity)), name: "Box", revision: 1))
        let localCentre = SIMD3<Double>((probe.render.localAABB.min + probe.render.localAABB.max) / 2)
        let body = try XCTUnwrap(STEPKit.body(
            from: try XCTUnwrap(OCCTKernel.primitiveShape(
                .box(width: 10, depth: 10, height: 10),
                placement: Transform3D(translation: centre - localCentre))), name: "Box", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        return body.id
    }

    /// A cylinder of radius 5 standing on the ground about x = 60, z = 0,
    /// 10 high.
    private func addCylinder(_ vm: EditorViewModel) throws {
        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let sketch = Sketch(plane: plane, entities: [
            .line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(5, 0)),
            .line(id: UUID(), a: SIMD2(5, 0), b: SIMD2(5, 10)),
            .line(id: UUID(), a: SIMD2(5, 10), b: SIMD2(0, 10)),
            .line(id: UUID(), a: SIMD2(0, 10), b: SIMD2(0, 0)),
        ])
        let profile = try XCTUnwrap(ProfileDetector.profiles(at: SIMD2(1, 2), in: sketch).first)
        let brep = try XCTUnwrap(OCCTKernel.revolveSolid(
            outer: profile, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: SIMD3(0, 1, 0), angleRadians: 2 * .pi))
        var body = try XCTUnwrap(STEPKit.body(from: brep, name: "Cylinder", revision: 1))
        body.transform = Transform3D(translation: SIMD3(60, 0, 0))
        vm.session.perform(AddBodyCommand(body: body))
    }

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 50, Float(z)), direction: SIMD3(0, -1, 0))
    }
    /// Seen from +z, looking at the box's front face.
    private func front(_ x: Double, _ y: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), Float(y), 50), direction: SIMD3(0, 0, -1))
    }
    /// From +x at the cylinder's side.
    private let atCylinderSide = Ray(origin: SIMD3(100, 5, 0.3), direction: SIMD3(-1, 0, 0))
    private let offModel = Ray(origin: SIMD3(100, 50, 100), direction: SIMD3(0, -1, 0))

    private func points(_ vm: EditorViewModel) -> [SIMD3<Double>] { vm.axisPicks.compactMap(\.point) }

    private func direction(_ vm: EditorViewModel) -> SIMD3<Double>? { vm.pendingAxisPreview?.direction }

    private func assertClose(_ a: SIMD3<Double>?, _ b: SIMD3<Double>, _ message: String = "",
                             accuracy: Double = 1e-3, file: StaticString = #filePath, line: UInt = #line) {
        guard let a else { return XCTFail("nil \(message)", file: file, line: line) }
        XCTAssertLessThan(simd_length(a - b), accuracy, "\(a) vs \(b) \(message)", file: file, line: line)
    }

    private func assertAlong(_ a: SIMD3<Double>?, _ b: SIMD3<Double>, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let a else { return XCTFail("no axis \(message)", file: file, line: line) }
        XCTAssertEqual(abs(simd_dot(simd_normalize(a), b)), 1, accuracy: 1e-6, message, file: file, line: line)
    }

    // MARK: Perpendicular to Face at Point

    func testOneTapPicksTheFaceAndThePoint() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face, .point])
        assertClose(points(vm).first, SIMD3(42, 10, 1.3), "a free spot is taken")
        assertClose(vm.pendingAxisPreview?.origin, SIMD3(42, 10, 1.3))
        assertAlong(direction(vm), SIMD3(0, 1, 0))
        XCTAssertTrue(vm.canCommitAxis)
        XCTAssertEqual(vm.axisSlotRows.map(\.pickIndex), [0, 1])
        XCTAssertEqual(vm.scene.pointMarkers.filter { $0.style == .hint }.count, 9, "the face's snap points")

        // A corner within reach is taken instead of the spot.
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(44.95, 4.95)))
        assertClose(points(vm).first, SIMD3(45, 10, 5))
    }

    func testDraggingThePointSnapsGoesRedOffTheModelAndComesBack() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertTrue(vm.beginConstructionPointDrag())
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .active)
        vm.updateConstructionPointDrag(ray: down(40.05, 0.05))
        assertClose(points(vm).first, SIMD3(40, 10, 0), "the face's centre")
        vm.updateConstructionPointDrag(ray: front(41, 3))
        assertClose(points(vm).first, SIMD3(41, 3, 5), "anywhere on the model")
        assertAlong(direction(vm), SIMD3(0, 1, 0), "the direction stays the face's")
        vm.updateConstructionPointDrag(ray: offModel)
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .invalid)
        vm.endConstructionPointDrag()
        assertClose(points(vm).first, SIMD3(42, 10, 1.3), "back where the drag began")
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .picked)
    }

    func testATapOnTheDotOrTheFaceTakesThatPickBackAndKeepsTheOther() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face], "the dot")
        XCTAssertNil(vm.pendingAxisPreview)
        vm.handle(.tap(ray: down(38, -2)))
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face, .point], "a tap on the face then places the point")
        assertClose(points(vm).first, SIMD3(38, 10, -2))

        vm.handle(.tap(ray: down(41, 3)))
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.point], "the face, at another free spot")
        XCTAssertEqual(vm.axisSlotRows.map(\.pickIndex), [nil, 0])

        // By row.
        vm.handle(.tap(ray: down(41, 3)))
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face, .point])
        vm.removeAxisPicks(at: [1])
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face])
        vm.handle(.tap(ray: down(38, -2)))
        vm.removeAxisPicks(at: [0])
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.point])
        assertClose(points(vm).first, SIMD3(38, 10, -2))
    }

    func testATapOnASnapPointMovesThePointAndAnotherFaceTurnsTheAxis() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        vm.handle(.tap(ray: down(44.95, -4.95)))
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face, .point])
        assertClose(points(vm).first, SIMD3(45, 10, -5), "a corner of the picked face")

        vm.handle(.tap(ray: front(41, 3)))
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face, .point])
        assertClose(points(vm).first, SIMD3(45, 10, -5), "the point stays")
        assertAlong(direction(vm), SIMD3(0, 0, 1), "the front face's normal")
    }

    /// A sketch point moves the point there even on a face that is not picked.
    func testATapOnASketchPointOnAnotherFaceMovesThePoint() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        // Lying on the box's front face (z = 5).
        let plane = SketchPlane(origin: SIMD3(0, 0, 5), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        vm.session.perform(AddSketchCommand(sketch: Sketch(plane: plane, entities: [
            .line(id: UUID(), a: SIMD2(38, 3), b: SIMD2(42, 7)),
        ])))
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        vm.handle(.tap(ray: front(38.03, 3.03)))
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face, .point])
        assertClose(points(vm).first, SIMD3(38, 3, 5))
        assertAlong(direction(vm), SIMD3(0, 1, 0), "the direction stays the top face's")

        // The dot is on the front face now, so its corners count too.
        vm.handle(.tap(ray: front(44.95, 0.05)))
        assertClose(points(vm).first, SIMD3(45, 0, 5), "a corner of the face under the dot")
    }

    func testARoundFaceIsRefusedWithANoticeAndThePicksStay() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        try addCylinder(vm)
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: atCylinderSide))
        XCTAssertTrue(vm.axisPicks.isEmpty)
        XCTAssertEqual(vm.notice, "That face is curved. Tap a flat face or a plane.")

        vm.beginAxisTool(.twoPlanes)
        vm.handle(.tap(ray: down(42, 1.3)))
        vm.notice = nil
        vm.handle(.tap(ray: atCylinderSide))
        XCTAssertEqual(vm.axisPicks.count, 1, "kept")
        XCTAssertEqual(vm.notice, "That face is curved. Tap a flat face or a plane.")

        // A flat face where a round one is wanted.
        vm.beginAxisTool(.cylinder)
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertTrue(vm.axisPicks.isEmpty)
        XCTAssertEqual(vm.notice, "That face is flat. Tap a cylinder or cone.")
    }

    func testASelectedFaceBringsItsCentre() throws {
        let vm = try makeViewModel()
        let id = try addBox(vm)
        for _ in 0..<2 where vm.mode != .faceSelected(id) {
            vm.handle(.tap(ray: down(42, 1)))
        }
        XCTAssertEqual(vm.mode, .faceSelected(id))
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        XCTAssertEqual(vm.axisPicks.map(\.kind), [.face, .point])
        assertClose(points(vm).first, SIMD3(40, 10, 0))
        XCTAssertNotNil(vm.pendingAxisPreview)
    }

    // MARK: Through 2 Points

    func testTwoPointsSnapDragAndComeBackOffTheModel() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.twoPoints)
        vm.handle(.tap(ray: down(44.97, 4.97)))
        vm.handle(.tap(ray: down(35.03, -4.97)))
        XCTAssertEqual(points(vm).count, 2)
        assertClose(points(vm).last, SIMD3(35, 10, -5))
        XCTAssertNotNil(vm.pendingAxisPreview)

        XCTAssertTrue(vm.beginConstructionPointDrag(index: 1))
        vm.updateConstructionPointDrag(ray: down(35.05, 4.95))
        assertClose(points(vm).last, SIMD3(35, 10, 5), "another corner")
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .active)
        vm.updateConstructionPointDrag(ray: down(42, 1.3))
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .invalid, "a free spot is refused")
        vm.updateConstructionPointDrag(ray: offModel)
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .invalid)
        vm.endConstructionPointDrag()
        assertClose(points(vm).last, SIMD3(35, 10, -5), "back where the drag began")
        assertClose(points(vm).first, SIMD3(45, 10, 5), "the other stays")
    }

    func testTwoPointsRefuseAFreeSpotAndLightTheFaceUp() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.twoPoints)
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertTrue(vm.axisPicks.isEmpty)
        guard case .face? = vm.constructionHint else { return XCTFail("no face lit up") }
        XCTAssertEqual(vm.scene.pointMarkers.filter { $0.style == .hint }.count, 9)
    }

    func testRemovingEitherPointKeepsTheOther() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.twoPoints)
        vm.handle(.tap(ray: down(44.97, 4.97)))
        vm.handle(.tap(ray: down(35.03, -4.97)))
        vm.handle(.tap(ray: down(44.97, 4.97)))
        XCTAssertEqual(points(vm).count, 1, "by tap")
        assertClose(points(vm).first, SIMD3(35, 10, -5))

        vm.handle(.tap(ray: down(44.97, 4.97)))
        XCTAssertEqual(vm.axisSlotRows.map(\.pickIndex), [0, 1])
        vm.removeAxisPicks(at: [1])
        XCTAssertEqual(points(vm).count, 1, "by row")
        assertClose(points(vm).first, SIMD3(35, 10, -5))
    }

    func testTwoPointsInTheSamePlaceSaySo() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.twoPoints)
        vm.handle(.tap(ray: down(44.97, 4.97)))
        vm.handle(.tap(ray: down(35.03, -4.97)))
        XCTAssertTrue(vm.beginConstructionPointDrag(index: 1))
        vm.updateConstructionPointDrag(ray: down(44.97, 4.97))
        vm.endConstructionPointDrag()
        XCTAssertNil(vm.pendingAxisPreview)
        XCTAssertFalse(vm.canCommitAxis)
        XCTAssertEqual(vm.axisToolPrompt, "The two points are in the same place")
    }

    func testATapJustBeyondAnEdgeDoesNotLandOnIt() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.twoPoints)
        vm.handle(.tap(ray: down(45.6, 0.3)))
        XCTAssertFalse(points(vm).contains { abs($0.y - 10) < 1e-3 }, "nothing on the top edge")
    }

    func testAGridPointCanBeTappedAgainOnceBothAreIn() throws {
        let vm = try makeViewModel()
        vm.beginAxisTool(.twoPoints)
        vm.handle(.tap(ray: down(10, 10)))
        vm.handle(.tap(ray: down(20, 10)))
        XCTAssertEqual(points(vm).count, 2)
        vm.handle(.tap(ray: down(10, 10)))
        XCTAssertEqual(points(vm).count, 1, "the grid point is taken back")
        assertClose(points(vm).first, SIMD3(20, 0, 10))
    }

    // MARK: Through 2 Planes, Automatic

    func testParallelFacesSaySoAndTheFirstStays() throws {
        for construction in [AxisConstruction.twoPlanes, .automatic] {
            let vm = try makeViewModel()
            try addBox(vm)
            try addBox(vm, centre: SIMD3(60, 3, 0))
            vm.beginAxisTool(construction)
            vm.handle(.tap(ray: down(42, 1.3)))
            vm.handle(.tap(ray: down(61, 1.3)))
            XCTAssertEqual(vm.axisPicks.count, 1, construction.rawValue)
            XCTAssertEqual(vm.notice, "Those are parallel, so they never meet. Tap another face.")
            if construction == .twoPlanes { XCTAssertNil(vm.pendingAxisPreview) }
        }
    }

    func testTwoPlanesAreCentredByTheirFaces() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginAxisTool(.twoPlanes)
        vm.handle(.tap(ray: down(42, 1.3)))
        vm.handle(.tap(ray: front(41, 3)))
        assertAlong(direction(vm), SIMD3(1, 0, 0))
        // Between where the faces were tapped, not near the world origin.
        assertClose(vm.pendingAxisPreview?.origin, SIMD3(41.5, 10, 5))

        // A picked face tapped again goes.
        vm.handle(.tap(ray: front(38, 6)))
        XCTAssertEqual(vm.axisPicks.count, 1)
    }

    func testAutomaticMissIsANotice() throws {
        let vm = try makeViewModel()
        vm.beginAxisTool(.automatic)
        vm.handle(.tap(ray: offModel))
        XCTAssertNotNil(vm.notice)
        XCTAssertNil(vm.errorMessage)
    }

    // MARK: Length

    func testSuggestedLengthsAndATypedOneStaying() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        let fallback = EditorViewModel.defaultAxisLength(for: vm.session.document)

        vm.beginAxisTool(.twoPoints)
        vm.handle(.tap(ray: down(44.97, 4.97)))
        vm.handle(.tap(ray: down(35.03, -4.97)))
        XCTAssertEqual(vm.pendingAxisPreview?.length ?? 0, 1.2 * simd_length(SIMD3(10.0, 0, 10)), accuracy: 1e-3)

        vm.setAxisLength(33)
        XCTAssertEqual(vm.pendingAxisPreview?.length ?? 0, 33, accuracy: 1e-9)
        vm.removeAxisPicks(at: [1])
        vm.handle(.tap(ray: down(35.03, 4.97)))
        XCTAssertEqual(vm.pendingAxisPreview?.length ?? 0, 33, accuracy: 1e-9, "a typed length stays")
        vm.stepAxisLength(up: true)
        XCTAssertGreaterThan(vm.axisLength, 33)

        vm.axisConstruction = .perpendicularToFaceAtPoint
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertEqual(vm.pendingAxisPreview?.length ?? 0, fallback, accuracy: 1e-9, "another construction starts over")

        // Along Edge spans its edge, typed or not.
        vm.beginAxisTool(.alongEdge)
        vm.setAxisLength(33)
        vm.handle(.tap(ray: down(45, 0)))
        XCTAssertTrue(vm.axisUsesOwnLength)
        XCTAssertEqual(vm.pendingAxisPreview?.length ?? 0, 11, accuracy: 1e-3)

        // Cylinder/Cone: a little past the face.
        try addCylinder(vm)
        vm.beginAxisTool(.cylinder)
        vm.handle(.tap(ray: atCylinderSide))
        guard case let .cylindrical(_, _, length)? = vm.axisPicks.first else { return XCTFail("no round face") }
        XCTAssertEqual(vm.pendingAxisPreview?.length ?? 0, length > 0 ? 1.2 * length : vm.axisDisplayLength,
                       accuracy: 1e-6)
    }

    // MARK: Picks that go away, tools that change

    func testHidingOrDeletingTheBodyDropsItsPicksAndHints() throws {
        let changes: [(String, (EditorViewModel, BodyID) -> Void)] = [
            ("hide", { $0.setItemHidden(.body($1), hidden: true) }),
            ("delete", { $0.deleteItem(.body($1)) }),
        ]
        for (name, change) in changes {
            let vm = try makeViewModel()
            let id = try addBox(vm)
            vm.beginAxisTool(.perpendicularToFaceAtPoint)
            vm.handle(.tap(ray: down(42, 1.3)))
            change(vm, id)
            // Hiding keeps the point; deleting a body also ends the tool.
            XCTAssertFalse(vm.axisPicks.contains { $0.kind == .face }, "\(name): the face goes")
            XCTAssertNil(vm.constructionFaceHost, name)

            let other = try makeViewModel()
            let box = try addBox(other)
            other.beginAxisTool(.twoPoints)
            other.handle(.tap(ray: down(42, 1.3)))
            XCTAssertNotNil(other.constructionHint)
            change(other, box)
            XCTAssertNil(other.constructionHint, name)
            XCTAssertTrue(other.scene.pointMarkers.filter { $0.style == .hint }.isEmpty, name)
        }
    }

    func testSwitchingBetweenPlaneAndAxisLeavesNothingBehind() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        func assertClean(_ name: String) {
            XCTAssertNil(vm.constructionHint, name)
            XCTAssertNil(vm.constructionFaceHost, name)
            XCTAssertNil(vm.constructionPointHost, name)
            XCTAssertNil(vm.constructionPointDrag, name)
        }
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertTrue(vm.beginConstructionPointDrag())
        vm.beginPlaneTool(.threePoints)
        assertClean("axis to plane")

        vm.beginPlaneTool(.parallelToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertNotNil(vm.constructionFaceHost)
        vm.beginAxisTool(.twoPoints)
        assertClean("plane to axis")

        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertNotNil(vm.constructionHint)
        vm.cancelAxisTool()
        assertClean("cancel")
    }

    // MARK: Drawing

    func testAxesAreDrawnAsAxesFinishedAndPendingButNotHidden() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        let shown = try XCTUnwrap(ConstructionAxis(origin: SIMD3(0, 5, 0), direction: SIMD3(1, 0, 0), length: 20))
        let hidden = try XCTUnwrap(ConstructionAxis(origin: SIMD3(0, 7, 0), direction: SIMD3(0, 0, 1), length: 20))
        vm.session.perform(AddConstructionAxisCommand(axis: shown))
        vm.session.perform(AddConstructionAxisCommand(axis: hidden))
        vm.setAxisHidden(hidden.id, hidden: true)
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        let pending = try XCTUnwrap(vm.pendingAxisPreview)

        let scene = vm.scene
        XCTAssertEqual(scene.axes, [AxisDrawable(shown), AxisDrawable(pending)])
        let lines = scene.sketchLines.flatMap(\.segments)
        for axis in scene.axes {
            XCTAssertFalse(lines.contains(axis.start) && lines.contains(axis.end), "not a sketch line")
        }
    }

    func testTheViewBoundsTakeInTheAxes() throws {
        var scene = ViewportScene()
        XCTAssertNil(scene.worldBounds)
        let axis = try XCTUnwrap(ConstructionAxis(origin: SIMD3(100, 0, 0), direction: SIMD3(0, 1, 0), length: 40))
        scene.axes = [AxisDrawable(axis)]
        let bounds = try XCTUnwrap(scene.worldBounds)
        XCTAssertEqual(bounds.min, SIMD3<Float>(100, -20, 0))
        XCTAssertEqual(bounds.max, SIMD3<Float>(100, 20, 0))
    }
}
