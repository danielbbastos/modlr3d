//
//  PlaneHandlesTests.swift
//  modlr3dTests
//
//  Construct ▸ Plane's hands-on tools: Parallel to Face at Point (one tap,
//  then a draggable, snapping point), Through Edge at Angle (one tap, then a
//  ring), Through 3 Points, On Curve at Point and Perpendicular to Edge at
//  Point (dots dragged between snap points and along curves) and Midplane
//  between face middles; their option rows and size; and the dots picked
//  points are drawn with.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class PlaneHandlesTests: XCTestCase {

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
        let project = Project(name: "Plane Handles")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// A 10 mm cube spanning 35…45, 0…10, −5…5 (off the origin tiles).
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

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 50, Float(z)), direction: SIMD3(0, -1, 0))
    }
    /// Seen from +z, looking at the box's front face.
    private func front(_ x: Double, _ y: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), Float(y), 50), direction: SIMD3(0, 0, -1))
    }
    private let offModel = Ray(origin: SIMD3(100, 50, 100), direction: SIMD3(0, -1, 0))

    private func point(_ vm: EditorViewModel) -> SIMD3<Double>? { vm.constructionPointHandles.first?.position }

    private func faceNormal(_ vm: EditorViewModel) -> SIMD3<Double>? {
        for case let .face(_, normal) in vm.planePicks { return normal }
        return nil
    }

    private func assertClose(_ a: SIMD3<Double>?, _ b: SIMD3<Double>, _ message: String = "",
                             accuracy: Double = 1e-3, file: StaticString = #filePath, line: UInt = #line) {
        guard let a else { return XCTFail("nil \(message)", file: file, line: line) }
        XCTAssertLessThan(simd_length(a - b), accuracy, "\(a) vs \(b) \(message)", file: file, line: line)
    }

    // MARK: Parallel to Face at Point

    func testOneTapPicksTheFaceAndThePoint() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face, .point])
        assertClose(point(vm), SIMD3(42, 10, 1.3))
        XCTAssertNotNil(vm.pendingPlanePreview)
        XCTAssertTrue(vm.canCommitPlane)
    }

    func testTheReferenceFaceOffersItsCornersMiddlesAndCentre() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        let hints = vm.scene.pointMarkers.filter { $0.style == .hint }.map(\.position)
        XCTAssertEqual(hints.count, 9, "4 corners, 4 edge middles, the centre")
        XCTAssertTrue(hints.allSatisfy { abs($0.y - 10) < 1e-3 }, "only this face's")
        // Dots only: no picked point is a line cross any more.
        XCTAssertEqual(vm.scene.pointMarkers.filter { $0.style == .picked }.count, 1)
    }

    func testDraggingThePointSnapsAndKeepsThePlaneParallel() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertTrue(vm.beginConstructionPointDrag())
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .active)

        vm.updateConstructionPointDrag(ray: down(40.05, 0.05))
        assertClose(point(vm), SIMD3(40, 10, 0), "the face's centre")
        vm.updateConstructionPointDrag(ray: down(44.95, 4.95))
        assertClose(point(vm), SIMD3(45, 10, 5), "a corner")

        // Onto another face: the plane goes there, still level.
        vm.updateConstructionPointDrag(ray: front(41, 3))
        assertClose(point(vm), SIMD3(41, 3, 5))
        XCTAssertEqual(abs(vm.pendingPlanePreview?.plane.normal.y ?? 0), 1, accuracy: 1e-9)
        XCTAssertEqual(vm.pendingPlanePreview?.plane.origin.y ?? 0, 3, accuracy: 1e-3)
        XCTAssertNotEqual(vm.constructionPointHost, vm.constructionFaceHost)
        vm.endConstructionPointDrag()
        assertClose(point(vm), SIMD3(41, 3, 5))
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .picked)
    }

    func testLettingGoOffTheModelPutsThePointBack() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        let preview = vm.pendingPlanePreview?.plane
        XCTAssertTrue(vm.beginConstructionPointDrag())
        vm.updateConstructionPointDrag(ray: front(41, 3))
        vm.updateConstructionPointDrag(ray: offModel)
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .invalid)
        vm.endConstructionPointDrag()
        assertClose(point(vm), SIMD3(42, 10, 1.3))
        XCTAssertEqual(vm.pendingPlanePreview?.plane, preview)
        XCTAssertEqual(vm.constructionPointHost, vm.constructionFaceHost)

        // Back on the model before letting go: it stays where it was put.
        XCTAssertTrue(vm.beginConstructionPointDrag())
        vm.updateConstructionPointDrag(ray: offModel)
        vm.updateConstructionPointDrag(ray: down(38, -2))
        vm.endConstructionPointDrag()
        assertClose(point(vm), SIMD3(38, 10, -2))
    }

    func testATapOnAnotherFaceMovesThePointAndAStrayOneDoesNot() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        vm.handle(.tap(ray: front(41, 3)))
        XCTAssertEqual(faceNormal(vm)?.y ?? 0, 1, accuracy: 1e-6, "the reference face stays")
        assertClose(point(vm), SIMD3(41, 3, 5))
        vm.handle(.tap(ray: offModel))
        assertClose(point(vm), SIMD3(41, 3, 5), "a stray tap")
    }

    func testTakingBackTheFaceKeepsThePointAndTheOtherWayRound() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        vm.handle(.tap(ray: down(42, 1.3)))
        vm.removePlanePicks(at: [0])
        XCTAssertEqual(vm.planePicks.map(\.kind), [.point])
        XCTAssertEqual(vm.planeNextSlot, .face)
        XCTAssertNil(vm.pendingPlanePreview)
        vm.handle(.tap(ray: front(41, 3)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face, .point])
        XCTAssertEqual(faceNormal(vm)?.z ?? 0, 1, accuracy: 1e-6)
        XCTAssertEqual(vm.pendingPlanePreview?.plane.origin.z ?? 0, 1.3, accuracy: 1e-3, "through the kept point")

        vm.removePlanePicks(at: [1])
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face])
        XCTAssertEqual(vm.planeNextSlot, .point)
    }

    func testASelectedFaceOpensWithThePlaneAtItsMiddle() throws {
        let vm = try makeViewModel()
        let id = try addBox(vm)
        for _ in 0..<2 where vm.mode != .faceSelected(id) { vm.handle(.tap(ray: down(42, 1))) }
        XCTAssertEqual(vm.mode, .faceSelected(id))
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        assertClose(point(vm), SIMD3(40, 10, 0))
        XCTAssertNotNil(vm.pendingPlanePreview)
    }

    // MARK: Through Edge at Angle

    /// The top front edge, tapped from above and so on the top face.
    private var edgeFromAbove: Ray { down(41.3, 4.97) }

    func testOneTapOnAnEdgePicksItAndTheFaceTapped() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        XCTAssertNil(vm.planeAngleHandleState)
        vm.handle(.tap(ray: edgeFromAbove))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .face])
        assertClose(faceNormal(vm), SIMD3(0, 1, 0))
        XCTAssertNotNil(vm.pendingPlanePreview)
        XCTAssertNotEqual(vm.planeAngleDegrees, 0, "never opens lying on its reference")
        XCTAssertNotNil(vm.planeAngleHandleState)

        // The same edge from the front measures from the front face.
        let other = try makeViewModel()
        try addBox(other)
        other.beginPlaneTool(.throughEdgeAtAngle)
        other.handle(.tap(ray: front(41.3, 9.97)))
        assertClose(faceNormal(other), SIMD3(0, 0, 1))
    }

    func testTheFaceMayComeFirstAndIsThenKept() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: front(40, 5)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face])
        XCTAssertEqual(vm.planeNextSlot, .edge)
        vm.handle(.tap(ray: edgeFromAbove))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .face])
        assertClose(faceNormal(vm), SIMD3(0, 0, 1), "the chosen face, not the one under the tap")
    }

    func testAnotherFaceSwitchesTheReferenceAndKeepsTheAngle() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: edgeFromAbove))
        vm.setPlaneAngle(30)
        vm.handle(.tap(ray: front(40, 5)))
        assertClose(faceNormal(vm), SIMD3(0, 0, 1))
        XCTAssertEqual(vm.planeAngleDegrees, 30)

        // The side face meets the edge end on: refused, nothing lost.
        vm.handle(.tap(ray: Ray(origin: SIMD3(90, 5, 0), direction: SIMD3(-1, 0, 0))))
        assertClose(faceNormal(vm), SIMD3(0, 0, 1))
        XCTAssertNotNil(vm.notice)
        XCTAssertNotNil(vm.pendingPlanePreview)
    }

    func testRetappingTakesBackOnlyThatPick() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: edgeFromAbove))
        vm.handle(.tap(ray: down(40, 0)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge], "the face")
        vm.handle(.tap(ray: down(40, 0)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .face])
        vm.handle(.tap(ray: edgeFromAbove))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face], "the edge")
    }

    func testAnotherEdgeBringsItsOwnFaceUnlessOneWasChosen() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: front(41.3, 9.97)))
        assertClose(faceNormal(vm), SIMD3(0, 0, 1))
        vm.handle(.tap(ray: down(40.7, -4.97)))
        assertClose(faceNormal(vm), SIMD3(0, 1, 0), "came with the first edge")

        // The top face chosen by hand: it stays for an edge that runs along it.
        vm.handle(.tap(ray: down(40, 0)))
        vm.handle(.tap(ray: down(40, 0)))
        vm.handle(.tap(ray: front(41.3, 9.97)))
        assertClose(faceNormal(vm), SIMD3(0, 1, 0))
        // One that doesn't gets the face beside it instead.
        vm.handle(.tap(ray: front(44.97, 5)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .face])
        assertClose(faceNormal(vm), SIMD3(0, 0, 1))
    }

    func testALineWithNoFaceBesideItAsksForOne() throws {
        let vm = try makeViewModel()
        vm.session.perform(AddSketchCommand(sketch: Sketch(
            plane: .ground, entities: [.line(id: UUID(), a: SIMD2(-5, 30), b: SIMD2(5, 30))])))
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: down(1, -30.05)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge])
        XCTAssertEqual(vm.planeNextSlot, .face)
        XCTAssertTrue(vm.originTilesActive)
    }

    /// An origin plane picked before the edge can still be switched and
    /// taken back, and a body face hides the tiles until it is.
    func testAnOriginPlaneMayComeBeforeTheEdge() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        XCTAssertTrue(vm.originTilesActive)
        let ground = down(1, 1), upright = front(1, 1)
        vm.handle(.tap(ray: ground))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face])
        assertClose(faceNormal(vm), SIMD3(0, 1, 0))
        XCTAssertTrue(vm.originTilesActive, "to switch or take it back")
        vm.handle(.tap(ray: upright))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face])
        assertClose(faceNormal(vm), SIMD3(0, 0, 1))
        vm.handle(.tap(ray: upright))
        XCTAssertTrue(vm.planePicks.isEmpty)

        vm.handle(.tap(ray: down(40, 0)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face])
        XCTAssertFalse(vm.originTilesActive)
    }

    func testTheRingLiesInThePlaneItTurns() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: edgeFromAbove))
        for degrees in [0.0, 30, 90, -135, 180] {
            vm.setPlaneAngle(degrees)
            let handle = try XCTUnwrap(vm.planeAngleHandleState)
            let plane = try XCTUnwrap(vm.pendingPlanePreview?.plane)
            assertClose(handle.center, SIMD3(40, 10, 5))
            XCTAssertEqual(simd_dot(handle.handlePoint - plane.origin, simd_normalize(plane.normal)), 0,
                           accuracy: 1e-6, "\(degrees)")
        }
        vm.setPlaneAngle(0)
        XCTAssertGreaterThan(try XCTUnwrap(vm.planeAngleHandleState).handlePoint.z, 5, "clear of the face at 0°")
    }

    func testDraggingTheRingStepsAndWrapsAtHalfATurn() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        let snapped = AppSettings.shared.snapToGrid
        AppSettings.shared.snapToGrid = true
        defer { AppSettings.shared.snapToGrid = snapped }
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: edgeFromAbove))
        vm.setPlaneAngle(170)
        let handle = try XCTUnwrap(vm.planeAngleHandleState)
        func ray(_ degrees: Double) -> Ray {
            let p = handle.point(atDegrees: degrees) + handle.axis * 30
            return Ray(origin: SIMD3<Float>(p), direction: SIMD3<Float>(-handle.axis))
        }
        XCTAssertTrue(vm.beginPlaneAngleDrag(ray: ray(170)))
        vm.updatePlaneAngleDrag(ray: ray(176), screenAlong: 0)
        XCTAssertEqual(vm.planeAngleDegrees, 175, accuracy: 1e-6)
        vm.updatePlaneAngleDrag(ray: ray(200), screenAlong: 0)
        XCTAssertEqual(vm.planeAngleDegrees, -160, accuracy: 1e-6)
        XCTAssertTrue(vm.scene.profileFills.count == 1, "only the plane while it turns")
        vm.endPlaneAngleDrag()
        XCTAssertGreaterThan(vm.scene.profileFills.count, 1)
    }

    func testAnglesStayWithinHalfATurn() {
        for (typed, shown) in [(0.0, 0.0), (180, 180), (-180, 180), (190, -170), (-190, 170), (360, 0), (725, 5)] {
            XCTAssertEqual(EditorViewModel.halfTurn(typed), shown, accuracy: 1e-9, "\(typed)")
        }
    }

    func testATypedAngleApplies() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: edgeFromAbove))
        vm.commitPlaneAngleEdit("90")
        XCTAssertEqual(vm.mode, .idle)
        let plane = try XCTUnwrap(vm.session.document.planes.last)
        XCTAssertEqual(abs(simd_normalize(plane.plane.normal).z), 1, accuracy: 1e-6)
    }

    func testTheAngleOpensAtItsDefaultEveryTime() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.setPlaneAngle(0)
        vm.cancelPlaneTool()
        vm.beginPlaneTool(.throughEdgeAtAngle)
        XCTAssertEqual(vm.planeAngleDegrees, EditorViewModel.defaultPlaneAngle)
    }

    // MARK: Through 3 Points

    private func hints(_ vm: EditorViewModel) -> [SIMD3<Double>] {
        vm.scene.pointMarkers.filter { $0.style == .hint }.map(\.position)
    }

    func testATapAwayFromSnapPointsLightsTheFaceAndShowsThem() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.threePoints)
        let fills = vm.scene.profileFills.count
        vm.handle(.tap(ray: down(42, 1.3)))
        XCTAssertTrue(vm.planePicks.isEmpty, "a free spot on a face is no point")
        XCTAssertEqual(hints(vm).count, 9, "4 corners, 4 edge middles, the centre")
        XCTAssertEqual(vm.scene.profileFills.count, fills + 1)
        XCTAssertNil(vm.notice)

        vm.handle(.tap(ray: down(40.1, 0.1)))
        assertClose(vm.constructionPointHandles.first?.position, SIMD3(40, 10, 0), "the centre")
        XCTAssertTrue(hints(vm).isEmpty)
        XCTAssertEqual(vm.scene.profileFills.count, fills)
    }

    func testEachOfThreePointsCanBeDraggedToASnapPoint() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.threePoints)
        for ray in [down(45, 5), down(35, 5), down(35, -5)] { vm.handle(.tap(ray: ray)) }
        XCTAssertEqual(vm.constructionPointHandles.map(\.index), [0, 1, 2])
        XCTAssertEqual(abs(try XCTUnwrap(vm.pendingPlanePreview).plane.normal.y), 1, accuracy: 1e-6)

        XCTAssertTrue(vm.beginConstructionPointDrag(index: 1))
        vm.updateConstructionPointDrag(ray: front(35.05, 0.05))
        assertClose(vm.constructionPointHandles[1].position, SIMD3(35, 0, 5), "the corner below")
        XCTAssertEqual(vm.scene.pointMarkers.filter { $0.style == .active }.count, 1)
        XCTAssertFalse(hints(vm).isEmpty)
        let tilted = try XCTUnwrap(vm.pendingPlanePreview).plane

        // Between snap points: red, and back where it began when let go.
        vm.updateConstructionPointDrag(ray: front(42, 3))
        XCTAssertEqual(vm.scene.pointMarkers.last { $0.style != .hint && $0.style != .picked }?.style, .invalid)
        XCTAssertEqual(vm.pendingPlanePreview?.plane, tilted, "the plane waits")
        vm.endConstructionPointDrag()
        assertClose(vm.constructionPointHandles[1].position, SIMD3(35, 10, 5))
        XCTAssertTrue(hints(vm).isEmpty)

        XCTAssertTrue(vm.beginConstructionPointDrag(index: 1))
        vm.updateConstructionPointDrag(ray: front(35.05, 0.05))
        vm.endConstructionPointDrag()
        assertClose(vm.constructionPointHandles[1].position, SIMD3(35, 0, 5))
        assertClose(vm.constructionPointHandles[0].position, SIMD3(45, 10, 5), "the others stay")
        assertClose(vm.constructionPointHandles[2].position, SIMD3(35, 10, -5))
    }

    func testTappingAGridPointAgainTakesItBackOnceAllAreIn() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.threePoints)
        for ray in [down(20, 20), down(30, 20), down(20, 30)] { vm.handle(.tap(ray: ray)) }
        XCTAssertNotNil(vm.pendingPlanePreview)

        vm.handle(.tap(ray: down(25, 25)))
        XCTAssertEqual(vm.planePicks.count, 3, "bare ground changes nothing")
        XCTAssertNotNil(vm.notice)

        vm.handle(.tap(ray: down(30.05, 20)))
        XCTAssertEqual(vm.constructionPointHandles.count, 2)
        assertClose(vm.constructionPointHandles.first?.position, SIMD3(20, 0, 20))
        assertClose(vm.constructionPointHandles.last?.position, SIMD3(20, 0, 30))
        XCTAssertNil(vm.pendingPlanePreview)
    }

    func testASketchCurveShowsItsOwnSnapPoints() throws {
        let vm = try makeViewModel()
        let sketch = Sketch(plane: .ground, entities: [.line(id: UUID(), a: SIMD2(-5, 30), b: SIMD2(5, 30))])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        vm.beginPlaneTool(.threePoints)
        vm.handle(.tap(ray: down(2, -30.05)))
        XCTAssertTrue(vm.planePicks.isEmpty)
        XCTAssertEqual(hints(vm).count, 3, "ends and middle")
        vm.setItemHidden(.sketch(sketch.id), hidden: true)
        XCTAssertTrue(hints(vm).isEmpty, "gone with the sketch")
        vm.setItemHidden(.sketch(sketch.id), hidden: false)
        vm.handle(.tap(ray: down(0.05, -30.05)))
        assertClose(vm.constructionPointHandles.first?.position, SIMD3(0, 0, -30))
    }

    // MARK: On Curve at Point

    func testThePointSlidesAlongItsCurveAndOntoAnother() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.onCurveAtPoint)
        vm.handle(.tap(ray: edgeFromAbove))
        assertClose(point(vm), SIMD3(41.3, 10, 5))
        XCTAssertTrue(hints(vm).isEmpty, "only while dragging")
        XCTAssertTrue(vm.beginConstructionPointDrag())
        XCTAssertEqual(hints(vm).count, 3)

        vm.updateConstructionPointDrag(ray: down(37.5, 5.05))
        assertClose(point(vm), SIMD3(37.5, 10, 5))
        vm.updateConstructionPointDrag(ray: down(40.1, 5.05))
        assertClose(point(vm), SIMD3(40, 10, 5), "the middle")
        XCTAssertEqual(abs(try XCTUnwrap(vm.pendingPlanePreview).plane.normal.x), 1, accuracy: 1e-6)

        // Over a face, away from every curve: it keeps to its own.
        vm.updateConstructionPointDrag(ray: down(38, 2))
        assertClose(point(vm), SIMD3(38, 10, 5))
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .active, "never refused")

        vm.updateConstructionPointDrag(ray: down(45.02, -2))
        assertClose(point(vm), SIMD3(45, 10, -2), "the edge round the corner")
        XCTAssertEqual(abs(try XCTUnwrap(vm.pendingPlanePreview).plane.normal.z), 1, accuracy: 1e-6)
        vm.endConstructionPointDrag()
        assertClose(point(vm), SIMD3(45, 10, -2))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.curve])
        vm.commitPlane()
        XCTAssertEqual(vm.session.document.planes.count, 1)
    }

    func testATapNearACurvesEndLandsOnIt() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.onCurveAtPoint)
        vm.handle(.tap(ray: down(44.9, 4.97)))
        assertClose(point(vm), SIMD3(45, 10, 5))
        vm.handle(.tap(ray: down(44.9, 4.97)))
        XCTAssertTrue(vm.planePicks.isEmpty, "the same spot again takes it back")
    }

    // MARK: Perpendicular to Edge at Point

    func testOneTapOnAnEdgePutsThePlaneAcrossItThere() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        XCTAssertFalse(vm.originTilesActive)
        vm.handle(.tap(ray: edgeFromAbove))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .point])
        assertClose(point(vm), SIMD3(41.3, 10, 5))
        XCTAssertEqual(abs(try XCTUnwrap(vm.pendingPlanePreview).plane.normal.x), 1, accuracy: 1e-6)
        XCTAssertEqual(hints(vm).count, 3, "the edge's ends and middle")
    }

    /// Snap points reach 20 pt (0.2 mm here), edges 16.
    func testATapJustOutOfAnEdgesReachDoesNotPutThePointOnIt() throws {
        for (tap, place) in [(down(44.82, 1.7), "on the face"), (down(45.18, 1.7), "beside the box")] {
            let vm = try makeViewModel()
            try addBox(vm)
            vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
            vm.handle(.tap(ray: tap))
            XCTAssertEqual(vm.planePicks.map(\.kind), [], place)
            vm.handle(.tap(ray: edgeFromAbove))
            XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .point], place)
            assertClose(point(vm), SIMD3(41.3, 10, 5), place)
        }
    }

    func testATapJustOutOfAnotherEdgesReachMovesNothing() throws {
        for (tap, place) in [(down(44.82, 1.7), "on the face"), (down(45.18, 1.7), "beside the box")] {
            let vm = try makeViewModel()
            try addBox(vm)
            vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
            vm.handle(.tap(ray: edgeFromAbove))
            let picks = vm.planePicks
            vm.handle(.tap(ray: tap))
            XCTAssertEqual(vm.planePicks, picks, place)
        }
    }

    func testThePointGoesToSnapPointsAndStraightEdgesOnly() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        vm.handle(.tap(ray: edgeFromAbove))
        let edge = vm.planePicks[0]
        XCTAssertTrue(vm.beginConstructionPointDrag())
        vm.updateConstructionPointDrag(ray: front(44.98, 3))
        assertClose(point(vm), SIMD3(45, 3, 5), "along another edge")
        vm.updateConstructionPointDrag(ray: front(40.05, 5.05))
        assertClose(point(vm), SIMD3(40, 5, 5), "a face's centre")
        vm.updateConstructionPointDrag(ray: front(42, 3))
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .invalid)
        assertClose(vm.scene.pointMarkers.last?.position, SIMD3(42, 3, 5), "red under the finger")
        vm.endConstructionPointDrag()
        assertClose(point(vm), SIMD3(41.3, 10, 5))

        XCTAssertTrue(vm.beginConstructionPointDrag())
        vm.updateConstructionPointDrag(ray: offModel)
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .invalid)
        vm.updateConstructionPointDrag(ray: front(44.98, 3))
        vm.endConstructionPointDrag()
        assertClose(point(vm), SIMD3(45, 3, 5))
        XCTAssertEqual(vm.planePicks[0], edge, "the edge stays")
    }

    func testATapAlongAnotherEdgeTakesItAndASnapPointOnlyMovesThePoint() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        vm.handle(.tap(ray: edgeFromAbove))
        let first = vm.planePicks[0]
        vm.handle(.tap(ray: down(44.98, 0.05)))
        XCTAssertEqual(vm.planePicks[0], first)
        assertClose(point(vm), SIMD3(45, 10, 0), "the middle of the edge beside it")
        vm.handle(.tap(ray: down(42, 1.3)))
        assertClose(point(vm), SIMD3(45, 10, 0), "only shows the face's snap points")
        XCTAssertGreaterThan(hints(vm).count, 3)

        vm.handle(.tap(ray: down(44.98, -2)))
        assertClose(point(vm), SIMD3(45, 10, -2))
        XCTAssertEqual(abs(try XCTUnwrap(vm.pendingPlanePreview).plane.normal.z), 1, accuracy: 1e-6)
    }

    func testTakingBackTheEdgeOrThePointLeavesTheOther() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        vm.handle(.tap(ray: edgeFromAbove))
        vm.removePlanePicks(at: [0])
        XCTAssertEqual(vm.planePicks.map(\.kind), [.point])
        XCTAssertNil(vm.pendingPlanePreview)
        vm.handle(.tap(ray: front(44.98, 3)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .point])
        assertClose(point(vm), SIMD3(41.3, 10, 5), "the point is kept")
        XCTAssertEqual(abs(try XCTUnwrap(vm.pendingPlanePreview).plane.normal.y), 1, accuracy: 1e-6)

        vm.removePlanePicks(at: [1])
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge])
        vm.handle(.tap(ray: down(41.3, 4.97)))
        assertClose(point(vm), SIMD3(41.3, 10, 5))
        XCTAssertEqual(abs(try XCTUnwrap(vm.pendingPlanePreview).plane.normal.y), 1, accuracy: 1e-6,
                       "still across the picked edge")
    }

    /// The Y axis runs inside this box: a tap on the face in front of it
    /// means the face, not the axis.
    func testAnAxisHiddenInTheBodyTakesNeitherTheEdgeNorThePoint() throws {
        let vm = try makeViewModel()
        try addBox(vm, centre: SIMD3(0, 5, 0))
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        vm.handle(.tap(ray: down(1.3, 4.97)))
        let picks = vm.planePicks
        XCTAssertEqual(picks.map(\.kind), [.edge, .point])
        vm.handle(.tap(ray: front(0.05, 3)))
        XCTAssertEqual(vm.planePicks, picks)
        XCTAssertTrue(vm.beginConstructionPointDrag())
        vm.updateConstructionPointDrag(ray: front(0.05, 3))
        XCTAssertEqual(vm.scene.pointMarkers.last?.style, .invalid)
        vm.endConstructionPointDrag()
        XCTAssertEqual(vm.planePicks, picks)
    }

    func testAWorldAxisHasOnlyTheOriginToSnapTo() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        vm.handle(.tap(ray: down(12, 0.02)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .point])
        XCTAssertEqual(hints(vm), [.zero])
    }

    // MARK: Midplane

    func testMidplaneSitsBetweenTheFacesMiddles() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.midplane)
        vm.handle(.tap(ray: down(44, 3)))
        vm.handle(.tap(ray: Ray(origin: SIMD3(37, -50, -4), direction: SIMD3(0, 1, 0))))
        assertClose(vm.pendingPlanePreview?.plane.origin, SIMD3(40, 5, 0), "wherever the taps fell")
        XCTAssertTrue(vm.scene.pointMarkers.isEmpty, "whole faces are lit instead")
        XCTAssertTrue(vm.scene.profileFills.contains { $0.showsThrough }, "a face behind the body shows through")
        vm.handle(.tap(ray: down(38, 1)))
        XCTAssertEqual(vm.planePicks.count, 1, "a re-tap takes back only that face")
        assertClose(faceNormal(vm), SIMD3(0, -1, 0))
    }

    // MARK: Options

    func testSlotRowsFollowThePicks() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.throughEdgeAtAngle)
        XCTAssertEqual(vm.planeSlotRows.map(\.pickIndex), [nil, nil])
        vm.handle(.tap(ray: front(40, 5)))
        XCTAssertEqual(vm.planeSlotRows.map(\.pickIndex), [nil, 0], "the face, though the edge is open")
        vm.handle(.tap(ray: edgeFromAbove))
        XCTAssertEqual(vm.planeSlotRows.map(\.pickIndex), [0, 1])

        vm.beginPlaneTool(.midplane)
        vm.handle(.tap(ray: down(44, 3)))
        XCTAssertEqual(vm.planeSlotRows.map(\.pickIndex), [0, nil])
        XCTAssertNotEqual(vm.planeSlotRows[0].title, vm.planeSlotRows[1].title)
    }

    func testAChosenSizeIsBuiltAndForgottenNextTime() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        let automatic = vm.planeSize
        vm.handle(.tap(ray: down(42, 1.3)))
        vm.setPlaneSize(0)
        XCTAssertEqual(vm.planeSize, automatic, "no size at all is ignored")
        vm.setPlaneSize(33)
        XCTAssertEqual(vm.pendingPlanePreview?.size, 33)
        vm.commitPlane()
        XCTAssertEqual(vm.session.document.planes.last?.size, 33)
        vm.beginPlaneTool(.midplane)
        XCTAssertNil(vm.planeSizeOverride)
    }

    func testSteppingTheSizeNeverGoesTheOtherWay() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.midplane)
        let step = vm.dragStepMM
        vm.setPlaneSize(step * 2.5)
        vm.stepPlaneSize(up: false)
        XCTAssertEqual(vm.planeSize, step * 2, accuracy: 1e-9)
        vm.stepPlaneSize(up: false)
        vm.stepPlaneSize(up: false)
        XCTAssertEqual(vm.planeSize, step, accuracy: 1e-9)
        vm.setPlaneSize(step * 0.5)
        vm.stepPlaneSize(up: false)
        XCTAssertEqual(vm.planeSize, step * 0.5, accuracy: 1e-9)
        vm.stepPlaneSize(up: true)
        XCTAssertEqual(vm.planeSize, step, accuracy: 1e-9)
    }

    /// The options button follows the pill: a ring that closes takes its
    /// flag back, but never one another tool has raised meanwhile.
    func testARingOnlyTakesBackItsOwnValuePill() {
        func reports(_ drawn: Bool, owns: Bool, reported: Bool, open: Bool) -> Bool {
            RingHandleOverlay.reportsPill(isDrawn: drawn, owns: owns, reported: reported, toolOpen: open)
        }
        XCTAssertTrue(reports(true, owns: true, reported: false, open: true))
        XCTAssertTrue(reports(false, owns: true, reported: true, open: true))
        XCTAssertTrue(reports(false, owns: false, reported: true, open: false), "the tool closed")
        XCTAssertFalse(reports(false, owns: false, reported: true, open: true), "Sweep's path cancelled, back to Extrude")
        XCTAssertFalse(reports(false, owns: false, reported: false, open: false))
        XCTAssertFalse(reports(true, owns: false, reported: false, open: false))
    }

    // MARK: Dots

    func testMeasurePointsAreDotsAndTheirSpanALine() throws {
        let vm = try makeViewModel()
        try addBox(vm)
        vm.toggleMeasure()
        vm.measureType = .pointToPoint
        vm.measurePoints = [SIMD3(45, 10, 5), SIMD3(35, 10, 5)]
        let scene = vm.scene
        XCTAssertEqual(scene.pointMarkers.filter { $0.style == .picked }.map(\.position), vm.measurePoints)
        XCTAssertTrue(scene.sketchLines.contains { $0.segments == vm.measurePoints.map { SIMD3<Float>($0) } })
    }

    func testDotsKeepTheirSizeAndFaceTheCamera() {
        let right = SIMD3<Float>(1, 0, 0), up = SIMD3<Float>(0, 1, 0), side = SIMD3<Float>(0, 0, 1)
        for style in PointMarker.Style.allCases {
            let batches = PointMarkerMesh.batches(
                [PointMarker(position: SIMD3(3, 4, 0), style: style)], right: right, up: up,
                worldPerPoint: { 0.1 - $0.z * 0.01 }, towardEye: { _ in side })
            let layers = PointMarkerMesh.layers(style)
            XCTAssertEqual(batches.map(\.color), layers.map(\.color))
            for (batch, layer) in zip(batches, layers) {
                let depth = batch.triangles[0].z
                XCTAssertGreaterThan(depth, 0, "lifted off the surface")
                XCTAssertTrue(batch.triangles.allSatisfy { abs($0.z - depth) < 1e-6 })
                let reach = batch.triangles.map { simd_length(SIMD2($0.x - 3, $0.y - 4)) }.max() ?? 0
                XCTAssertEqual(reach, layer.radius * (0.1 - depth * 0.01), accuracy: 1e-4)
            }
        }
    }

    /// The number pad under the typed angle stays clear of the palette on
    /// either side, and is centred where the view is too narrow for that.
    func testAngleFieldKeepsTheNumberPadOffThePalette() {
        let size = CGSize(width: 915, height: 1316)
        XCTAssertEqual(RingHandleOverlay.fieldPosition(CGPoint(x: 189, y: 400), in: size), CGPoint(x: 320, y: 400))
        XCTAssertEqual(RingHandleOverlay.fieldPosition(CGPoint(x: 900, y: 400), in: size), CGPoint(x: 595, y: 400))
        XCTAssertEqual(RingHandleOverlay.fieldPosition(CGPoint(x: 460, y: 400), in: size), CGPoint(x: 460, y: 400))
        XCTAssertEqual(RingHandleOverlay.fieldPosition(CGPoint(x: 20, y: 400), in: CGSize(width: 400, height: 1316)).x, 200)
    }
}
