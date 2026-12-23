//
//  OffsetPlaneToolTests.swift
//  modlr3dTests
//
//  Construct ▸ Plane ▸ Offset Plane: always offset from a face or plane the
//  person can see (the origin tiles drawn while a face is wanted, a
//  construction plane, a flat body face), anchored on that reference rather
//  than the tapped point, and driven by the pull arrow and its value pill.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class OffsetPlaneToolTests: XCTestCase {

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
        let project = Project(name: "Offset Plane")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    @discardableResult
    private func addBox(_ vm: EditorViewModel, at translation: SIMD3<Double>) throws -> Body {
        let body = try XCTUnwrap(STEPKit.body(
            from: try XCTUnwrap(OCCTKernel.primitiveShape(
                .box(width: 10, depth: 10, height: 10),
                placement: Transform3D(translation: translation))), name: "Box", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        return body
    }

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 50, Float(z)), direction: SIMD3(0, -1, 0))
    }

    /// Off-centre on each origin tile (camera-less tiles span 0.3…2.3).
    private let groundRay = Ray(origin: SIMD3(2.0, 5, -0.6), direction: SIMD3(0, -1, 0))
    private let frontRay = Ray(origin: SIMD3(2.0, 0.6, 5), direction: SIMD3(0, 0, -1))
    private let sideRay = Ray(origin: SIMD3(5, 0.6, -2.0), direction: SIMD3(-1, 0, 0))

    private func originTileCount(_ vm: EditorViewModel) -> Int {
        vm.scene.planePickers.filter { $0.planeID == nil }.count
    }

    private func assertClose(_ a: SIMD3<Double>?, _ b: SIMD3<Double>, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let a else { return XCTFail("nil — \(message)", file: file, line: line) }
        XCTAssertLessThan(simd_length(a - b), 1e-4, "\(a) vs \(b) — \(message)", file: file, line: line)
    }

    // MARK: Origin tiles

    func testOriginTilesAreDrawnWhileAFaceIsWanted() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        XCTAssertEqual(vm.mode, .pickingPlaneReferences)
        XCTAssertEqual(originTileCount(vm), 3, "Offset shows the three origin planes")
        XCTAssertGreaterThan(vm.planeOffsetDistance, 0, "never opens at 0")

        vm.beginPlaneTool(.midplane)
        XCTAssertEqual(originTileCount(vm), 3, "Midplane wants a face too")

        vm.beginPlaneTool(.threePoints)
        XCTAssertEqual(originTileCount(vm), 0, "points need no plane tiles")
    }

    func testEachOriginPlanePicksWithItsNormalAtTheOrigin() throws {
        let cases: [(Ray, SIMD3<Double>)] = [
            (groundRay, SIMD3(0, 1, 0)), (frontRay, SIMD3(0, 0, 1)), (sideRay, SIMD3(1, 0, 0)),
        ]
        for (ray, normal) in cases {
            let vm = try makeViewModel()
            vm.beginPlaneTool(.offset)
            vm.handle(.tap(ray: ray))
            let reference = try XCTUnwrap(vm.planeOffsetReference)
            XCTAssertEqual(reference.source, .originPlane)
            assertClose(reference.origin, .zero, "anchored on the origin, not the tap")
            assertClose(reference.normal, normal)
            guard case let .face(origin, n)? = vm.planePicks.first else { return XCTFail("no pick") }
            assertClose(origin, .zero)
            assertClose(n, normal)
            let preview = try XCTUnwrap(vm.pendingPlanePreview)
            assertClose(preview.plane.origin, normal * vm.planeOffsetDistance)
            XCTAssertEqual(preview.size, reference.size)
            XCTAssertEqual(reference.size, 2 * PlanePicking.worldTileMax, accuracy: 1e-9,
                           "no body: sized by the tile, not a fixed length")
        }
    }

    func testAnOriginTileWinsOverABodyInFront() throws {
        let vm = try makeViewModel()
        try addBox(vm, at: .zero)
        vm.beginPlaneTool(.offset)
        let ray = down(2.0, -0.6) // from above the box, whose top is nearer than the tile
        let body = try XCTUnwrap(HitTester.pickBody(ray: ray, in: vm.scene))
        let tile = try XCTUnwrap(PlanePicking.pick(ray: ray, tiles: vm.worldPlaneTiles))
        XCTAssertLessThan(body.distance, tile.distance)
        vm.handle(.tap(ray: ray))
        XCTAssertEqual(vm.planeOffsetReference?.size, vm.planeDisplaySize, "sized by the model once there is one")
        XCTAssertEqual(vm.planeOffsetReference?.source, .originPlane,
                       "the tiles are drawn over the model, so the tile is what was tapped")
    }

    /// The axis tool shares the pick but draws no tiles: a face in front of
    /// an unseen origin plane must still be the one picked.
    func testTheAxisToolPicksTheFaceInFrontOfAnUndrawnOriginPlane() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm, at: .zero)
        let top = Double(box.render.localAABB.max.y)
        XCTAssertGreaterThan(top, 0)
        vm.mode = .pickingAxisReferences
        guard case let .face(origin, _)? = vm.constructionPick(.face, ray: down(2.0, -0.6)) else {
            return XCTFail("no pick")
        }
        XCTAssertEqual(origin.y, top, accuracy: 1e-4)
    }

    /// A 20 mm construction plane `y` above the ground, over the origin tiles.
    private func addLevelPlane(_ vm: EditorViewModel, y: Double) -> ConstructionPlane {
        let ground = SketchPlane.ground
        let plane = ConstructionPlane(
            plane: SketchPlane(origin: SIMD3(0, y, 0), xAxis: ground.xAxis, yAxis: ground.yAxis), size: 20)
        vm.session.perform(AddConstructionPlaneCommand(plane: plane))
        return plane
    }

    func testTheNearerOfAConstructionPlaneAndAnOriginTileWins() throws {
        let vm = try makeViewModel()
        let above = addLevelPlane(vm, y: 10)
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: down(2.0, -0.6)))
        XCTAssertEqual(vm.planeOffsetReference?.source, .constructionPlane(above.id), "in front of the tile")

        let fromBelow = Ray(origin: SIMD3(2.0, -50, -0.6), direction: SIMD3(0, 1, 0))
        vm.handle(.tap(ray: fromBelow))
        XCTAssertEqual(vm.planeOffsetReference?.source, .originPlane, "from below the tile is in front")
    }

    /// The axis tool draws no origin tiles, so one behind a construction
    /// plane must not take its tap.
    func testTheAxisToolPicksTheConstructionPlaneInFrontOfAnUndrawnOriginPlane() throws {
        let vm = try makeViewModel()
        _ = addLevelPlane(vm, y: 10)
        vm.mode = .pickingAxisReferences
        guard case let .face(origin, _)? = vm.constructionPick(.face, ray: down(2.0, -0.6)) else {
            return XCTFail("no pick")
        }
        XCTAssertEqual(origin.y, 10, accuracy: 1e-4)
    }

    /// A construction plane buried in a body can't be seen; the tile behind
    /// it is drawn over that body and can.
    func testATileWinsOverAConstructionPlaneBuriedInABody() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm, at: .zero)
        let bounds = box.render.localAABB
        _ = addLevelPlane(vm, y: Double(bounds.max.y) / 2)
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: down(2.0, -0.6)))
        XCTAssertEqual(vm.planeOffsetReference?.source, .originPlane)
    }

    // MARK: The reference is deleted or hidden

    private func assertReferenceDropped(_ vm: EditorViewModel, _ message: String,
                                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(vm.mode, .pickingPlaneReferences, "\(message): still asking", file: file, line: line)
        XCTAssertNil(vm.planeOffsetReference, message, file: file, line: line)
        XCTAssertTrue(vm.planePicks.isEmpty, message, file: file, line: line)
        XCTAssertNil(vm.pendingPlanePreview, message, file: file, line: line)
        XCTAssertNil(vm.pullArrowState, message, file: file, line: line)
        XCTAssertFalse(vm.canCommitPlane, message, file: file, line: line)
    }

    func testDeletingOrHidingThePickedPlaneDropsIt() throws {
        let changes: [(String, (EditorViewModel, ConstructionPlaneID) -> Void)] = [
            ("delete", { $0.deleteItem(.plane($1)) }),
            ("hide", { $0.setItemHidden(.plane($1), hidden: true) }),
        ]
        for (name, change) in changes {
            let vm = try makeViewModel()
            let plane = addLevelPlane(vm, y: 10)
            let other = addLevelPlane(vm, y: -30)
            vm.beginPlaneTool(.offset)
            vm.handle(.tap(ray: down(2.0, -0.6)))
            XCTAssertEqual(vm.planeOffsetReference?.source, .constructionPlane(plane.id))
            change(vm, other.id)
            XCTAssertNotNil(vm.planeOffsetReference, "\(name): another plane changes nothing")
            vm.setItemHidden(.plane(plane.id), hidden: false)
            XCTAssertNotNil(vm.planeOffsetReference, "showing it changes nothing")
            change(vm, plane.id)
            assertReferenceDropped(vm, name)
        }
    }

    func testDeletingOrHidingThePickedPlanesFolderDropsIt() throws {
        let changes: [(String, (EditorViewModel, ItemFolderID) -> Void)] = [
            ("delete folder", { $0.deleteItemFolderAndItems($1) }),
            ("hide folder", { $0.setItemFolderHidden($1, hidden: true) }),
        ]
        for (name, change) in changes {
            let vm = try makeViewModel()
            let plane = addLevelPlane(vm, y: 10)
            let folder = vm.createItemFolder(containing: [.plane(plane.id)])
            vm.beginPlaneTool(.offset)
            vm.handle(.tap(ray: down(2.0, -0.6)))
            XCTAssertNotNil(vm.planeOffsetReference)
            change(vm, folder)
            assertReferenceDropped(vm, name)
        }
    }

    func testHidingThePickedBodyDropsIt() throws {
        let changes: [(String, (EditorViewModel, BodyID) -> Void)] = [
            ("hide", { $0.setItemHidden(.body($1), hidden: true) }),
            ("invert visibility", { vm, _ in vm.invertBodyVisibility() }),
            ("delete", { $0.deleteItem(.body($1)) }),
        ]
        for (name, change) in changes {
            let vm = try makeViewModel()
            let box = try addBox(vm, at: SIMD3(40, 0, 0))
            let bounds = box.render.localAABB
            let centre = SIMD3<Double>((bounds.min + bounds.max) / 2)
            vm.beginPlaneTool(.offset)
            vm.handle(.tap(ray: down(centre.x + 2, centre.z + 1)))
            XCTAssertNotNil(vm.planeOffsetReference)
            change(vm, box.id)
            assertReferenceDropped(vm, name)
        }
    }

    // MARK: Construction planes and faces

    func testConstructionPlaneIsItsOwnReference() throws {
        let vm = try makeViewModel()
        let side = SketchPlane(origin: SIMD3(100, 0, 0), xAxis: SIMD3(0, 0, -1), yAxis: SIMD3(0, 1, 0))
        let visible = ConstructionPlane(plane: side, size: 20)
        let hiddenPlane = SketchPlane(origin: SIMD3(105, 0, 0), xAxis: SIMD3(0, 0, -1), yAxis: SIMD3(0, 1, 0))
        let hidden = ConstructionPlane(plane: hiddenPlane, size: 20, isHidden: true)
        vm.session.perform(AddConstructionPlaneCommand(plane: visible))
        vm.session.perform(AddConstructionPlaneCommand(plane: hidden))
        vm.beginPlaneTool(.offset)

        vm.handle(.tap(ray: Ray(origin: SIMD3(110, 3, -4), direction: SIMD3(-1, 0, 0))))
        let reference = try XCTUnwrap(vm.planeOffsetReference)
        XCTAssertEqual(reference.source, .constructionPlane(visible.id), "the hidden plane in front is ignored")
        assertClose(reference.origin, SIMD3(100, 0, 0), "centred on the plane, not the tap")
        XCTAssertEqual(reference.size, 20)
        XCTAssertEqual(vm.pendingPlanePreview?.size, 20)
    }

    func testBodyFaceIsCentredOnItsCentroid() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm, at: SIMD3(40, 0, 0))
        let bounds = box.render.localAABB
        let centre = SIMD3<Double>((bounds.min + bounds.max) / 2)
        let top = SIMD3(centre.x, Double(bounds.max.y), centre.z)
        vm.beginPlaneTool(.offset)

        vm.handle(.tap(ray: down(top.x + 3, top.z + 2)))
        let reference = try XCTUnwrap(vm.planeOffsetReference)
        guard case let .bodyFace(id, triangles, revision) = reference.source else {
            return XCTFail("\(reference.source)")
        }
        XCTAssertEqual(id, box.id)
        XCTAssertFalse(triangles.isEmpty)
        XCTAssertEqual(revision, box.meshRevision)
        assertClose(reference.origin, top, "the centroid, not the tapped point")
        assertClose(reference.normal, SIMD3(0, 1, 0), "outward")
        XCTAssertEqual(reference.size, 2.5 * 5 * 2.squareRoot(), accuracy: 1e-3)
        XCTAssertTrue(vm.planePickMarkers.isEmpty, "the face is highlighted, not marked")
        XCTAssertEqual(vm.planeToolPrompt, "Drag the arrow, or type a distance")
    }

    // MARK: Misses and switching

    func testAMissBeforeAPickLeavesNothingPending() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        XCTAssertEqual(vm.planeToolPrompt, "Tap a flat face or plane")
        vm.handle(.tap(ray: down(300, 300)))
        XCTAssertNil(vm.planeOffsetReference, "never a plane from a free point or the grid")
        XCTAssertTrue(vm.planePicks.isEmpty)
        XCTAssertNil(vm.pendingPlanePreview)
        XCTAssertNil(vm.pullArrowState)
        XCTAssertFalse(vm.canCommitPlane)
    }

    func testAMissAfterAPickKeepsEverything() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: groundRay))
        vm.planeOffsetDistance = 7
        let reference = vm.planeOffsetReference
        let preview = vm.pendingPlanePreview
        vm.handle(.tap(ray: down(300, 300)))
        XCTAssertEqual(vm.planeOffsetReference, reference)
        XCTAssertEqual(vm.pendingPlanePreview, preview)
        XCTAssertEqual(vm.planeOffsetDistance, 7)
        XCTAssertEqual(vm.planePicks.count, 1)
        XCTAssertTrue(vm.canCommitPlane)
    }

    func testSwitchingReferenceKeepsTheDistance() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: groundRay))
        vm.planeOffsetDistance = -6
        vm.handle(.tap(ray: frontRay))
        let reference = try XCTUnwrap(vm.planeOffsetReference)
        assertClose(reference.normal, SIMD3(0, 0, 1))
        XCTAssertEqual(vm.planePicks.count, 1)
        XCTAssertEqual(vm.planeOffsetDistance, -6)
        assertClose(vm.pendingPlanePreview?.plane.origin, SIMD3(0, 0, -6))
    }

    // MARK: Arrow, drag, pill

    func testArrowRunsFromTheReferenceAlongItsNormal() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        XCTAssertNil(vm.pullArrowState, "no arrow before a reference")
        vm.handle(.tap(ray: groundRay))
        vm.planeOffsetDistance = 8
        let arrow = try XCTUnwrap(vm.pullArrowState)
        XCTAssertEqual(arrow.origin, SIMD3(0, 8, 0))
        XCTAssertEqual(arrow.base, SIMD3(0, 0, 0))
        XCTAssertEqual(arrow.direction, SIMD3(0, 1, 0))
        let label = try XCTUnwrap(vm.extrudeArrowLabel)
        XCTAssertFalse(label.hasExtent)
    }

    /// A horizontal ray at height `y`: its closest point on the +Y axis.
    private func level(_ y: Float) -> Ray {
        Ray(origin: SIMD3(0, y, 50), direction: SIMD3(0, 0, -1))
    }

    func testDragCrossesZeroToANegativeDistance() throws {
        let vm = try makeViewModel()
        let snap = AppSettings.shared.snapToGrid
        defer { AppSettings.shared.snapToGrid = snap }
        AppSettings.shared.snapToGrid = false
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: groundRay))
        vm.planeOffsetDistance = 10
        XCTAssertTrue(vm.beginPlaneOffsetDrag(ray: level(10)))
        vm.updatePlaneOffsetDrag(ray: level(-7), screenDeltaWorld: 0)
        XCTAssertEqual(vm.planeOffsetDistance, -7, accuracy: 1e-4)
        assertClose(vm.pendingPlanePreview?.plane.origin, SIMD3(0, -7, 0))
        vm.endPlaneOffsetDrag()
        XCTAssertNil(vm.planeOffsetDragStart)
    }

    func testDragSnapsToTheGrid() throws {
        let vm = try makeViewModel()
        let snap = AppSettings.shared.snapToGrid
        defer { AppSettings.shared.snapToGrid = snap }
        AppSettings.shared.snapToGrid = true
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: groundRay))
        vm.planeOffsetDistance = 10
        XCTAssertTrue(vm.beginPlaneOffsetDrag(ray: level(10)))
        vm.updatePlaneOffsetDrag(ray: level(13.3), screenDeltaWorld: 0)
        let step = vm.dragStepMM
        XCTAssertEqual(vm.planeOffsetDistance, GridScale.snap(13.3, step: step), accuracy: 1e-3)
        XCTAssertEqual(remainder(vm.planeOffsetDistance, step), 0, accuracy: 1e-6)
    }

    func testTypedValueAppliesAndUndoRemovesThePlane() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: groundRay))
        vm.beginExtrudeArrowEdit()
        vm.commitExtrudeArrowEdit("-12")
        XCTAssertFalse(vm.editingExtrudeArrow)
        XCTAssertEqual(vm.mode, .idle)
        let plane = try XCTUnwrap(vm.session.document.planes.first)
        let expected = AppSettings.shared.unit.mm(fromDisplay: -12)
        assertClose(plane.plane.origin, SIMD3(0, expected, 0), "the sign as typed")
        vm.undo()
        XCTAssertTrue(vm.session.document.planes.isEmpty)
    }

    func testTypedZeroKeepsTheToolOpenWithApplyDisabled() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: groundRay))
        vm.commitExtrudeArrowEdit("0")
        XCTAssertEqual(vm.mode, .pickingPlaneReferences)
        XCTAssertEqual(vm.planeOffsetDistance, 0)
        XCTAssertFalse(vm.canCommitPlane)
        XCTAssertFalse(vm.canApplyBodyTool)
        vm.commitPlane()
        XCTAssertTrue(vm.session.document.planes.isEmpty)
    }

    func testOffsetArrowWinsOverTheSectionArrow() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        vm.sectionState = EditorViewModel.SectionState(basePlane: .worldXY)
        let onSectionArrow = Ray(origin: SIMD3(0, 10, 0), direction: SIMD3(0, -1, 0))
        XCTAssertNotNil(vm.sectionArrowHit(ray: onSectionArrow), "before a pick the section arrow is up")
        XCTAssertNil(vm.pullArrowState?.base)

        vm.handle(.tap(ray: groundRay))
        let arrow = try XCTUnwrap(vm.pullArrowState)
        XCTAssertEqual(arrow.base, SIMD3(0, 0, 0), "the offset arrow, not the section's")
        XCTAssertNil(vm.sectionArrowHit(ray: onSectionArrow))
    }

    // MARK: Make Offset Plane, cancel

    func testMakeOffsetPlaneSeedsTheSelectedFace() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm, at: SIMD3(40, 0, 0))
        let bounds = box.render.localAABB
        let centre = SIMD3<Double>((bounds.min + bounds.max) / 2)
        for _ in 0..<2 where vm.mode != .faceSelected(box.id) {
            vm.handle(.tap(ray: down(centre.x + 2, centre.z + 1)))
        }
        XCTAssertEqual(vm.mode, .faceSelected(box.id))

        vm.beginOffsetPlane()
        XCTAssertEqual(vm.mode, .pickingPlaneReferences)
        XCTAssertEqual(vm.planeConstruction, .offset)
        XCTAssertNil(vm.toolContext)
        let reference = try XCTUnwrap(vm.planeOffsetReference)
        guard case let .bodyFace(id, triangles, _) = reference.source else {
            return XCTFail("\(reference.source)")
        }
        XCTAssertEqual(id, box.id)
        XCTAssertFalse(triangles.isEmpty)
        assertClose(reference.origin, SIMD3(centre.x, Double(bounds.max.y), centre.z))
        XCTAssertNotNil(vm.pullArrowState)
        XCTAssertTrue(vm.canCommitPlane)
    }

    func testAnOpenValueFieldDoesNotCarryIntoTheTool() throws {
        let vm = try makeViewModel()
        vm.beginExtrudeArrowEdit()
        vm.beginPlaneTool(.offset)
        XCTAssertFalse(vm.editingExtrudeArrow)
    }

    func testCancelClearsEverything() throws {
        let vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: groundRay))
        vm.beginExtrudeArrowEdit()
        vm.cancelPlaneTool()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertNil(vm.planeOffsetReference)
        XCTAssertTrue(vm.planePicks.isEmpty)
        XCTAssertNil(vm.pendingPlanePreview)
        XCTAssertNil(vm.pullArrowState)
        XCTAssertNil(vm.extrudeArrowLabel)
        XCTAssertFalse(vm.editingExtrudeArrow)
        XCTAssertEqual(originTileCount(vm), 0)
    }

    func testDefaultDistanceRule() {
        XCTAssertEqual(EditorViewModel.defaultPlaneOffset(gridSpacingMM: nil), 10)
        XCTAssertEqual(EditorViewModel.defaultPlaneOffset(gridSpacingMM: 2), 10)
        XCTAssertEqual(EditorViewModel.defaultPlaneOffset(gridSpacingMM: 0.5), 2.5)
    }
}
