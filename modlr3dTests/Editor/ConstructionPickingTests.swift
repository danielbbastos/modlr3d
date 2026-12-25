//
//  ConstructionPickingTests.swift
//  modlr3dTests
//
//  Construct ▸ Plane and Construct ▸ Axis share one picker: edges, sketch
//  lines and curves, axes and the world axes by their distance from the
//  tap; origin tiles offered exactly when a face is wanted; a re-tap
//  removes a pick; deleting or hiding an item drops its picks; a selection
//  seeds the first slot; and any cylinder or cone gives its axis.
//

import XCTest
import SwiftData
import simd
import Euclid
@testable import modlr3d

@MainActor
final class ConstructionPickingTests: XCTestCase {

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
        let project = Project(name: "Construction Picking")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    // MARK: Fixtures

    private struct Box {
        let id: BodyID
        let min: SIMD3<Double>
        let max: SIMD3<Double>
        var centre: SIMD3<Double> { (min + max) / 2 }
    }

    /// A 10 mm box whose centre is at `centre`.
    @discardableResult
    private func addBox(_ vm: EditorViewModel, centre: SIMD3<Double> = SIMD3(0, 5, 0)) throws -> Box {
        let probe = try XCTUnwrap(STEPKit.body(
            from: try XCTUnwrap(OCCTKernel.primitiveShape(
                .box(width: 10, depth: 10, height: 10), placement: .identity)), name: "Box", revision: 1))
        let localCentre = SIMD3<Double>((probe.render.localAABB.min + probe.render.localAABB.max) / 2)
        let body = try XCTUnwrap(STEPKit.body(
            from: try XCTUnwrap(OCCTKernel.primitiveShape(
                .box(width: 10, depth: 10, height: 10),
                placement: Transform3D(translation: centre - localCentre))), name: "Box", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        let aabb = body.render.localAABB
        return Box(id: body.id, min: SIMD3<Double>(aabb.min), max: SIMD3<Double>(aabb.max))
    }

    @discardableResult
    private func addGroundSketch(_ vm: EditorViewModel, _ entities: [SketchEntity]) -> Sketch {
        let sketch = Sketch(plane: .ground, entities: entities)
        vm.session.perform(AddSketchCommand(sketch: sketch))
        return sketch
    }

    @discardableResult
    private func addAxis(_ vm: EditorViewModel, origin: SIMD3<Double>, direction: SIMD3<Double>) throws
        -> ConstructionAxis {
        let axis = try XCTUnwrap(ConstructionAxis(origin: origin, direction: direction, length: 20))
        vm.session.perform(AddConstructionAxisCommand(axis: axis))
        return axis
    }

    private func addLevelPlane(_ vm: EditorViewModel, y: Double) -> ConstructionPlane {
        let ground = SketchPlane.ground
        let plane = ConstructionPlane(
            plane: SketchPlane(origin: SIMD3(0, y, 0), xAxis: ground.xAxis, yAxis: ground.yAxis), size: 20)
        vm.session.perform(AddConstructionPlaneCommand(plane: plane))
        return plane
    }

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 50, Float(z)), direction: SIMD3(0, -1, 0))
    }

    /// Off-centre on each origin tile (camera-less tiles span 0.3…2.3).
    private let groundRay = Ray(origin: SIMD3(2.0, 5, 0.6), direction: SIMD3(0, -1, 0))
    private let groundRayElsewhere = Ray(origin: SIMD3(1.2, 5, 1.4), direction: SIMD3(0, -1, 0))
    private let frontRay = Ray(origin: SIMD3(2.0, 0.6, 5), direction: SIMD3(0, 0, -1))

    private func originTiles(_ vm: EditorViewModel) -> [PlanePickerTile] {
        vm.scene.planePickers.filter { $0.planeID == nil }
    }

    private func isOrigin(_ source: ConstructionSource?) -> Bool {
        if case .originPlane? = source { return true }
        return false
    }

    // MARK: Edge slot sources

    func testEachEdgeSourceFillsAnEdgeSlot() throws {
        // A straight body edge, tapped on the top face beside it.
        var vm = try makeViewModel()
        let box = try addBox(vm)
        vm.beginAxisTool(.alongEdge)
        vm.handle(.tap(ray: down(box.centre.x + 1, box.max.z - 0.03)))
        guard case let .bodyEdge(id, _, _)? = vm.axisPickSources.first,
              case let .edge(start, end)? = vm.axisPicks.first else {
            return XCTFail("body edge: \(vm.axisPickSources)")
        }
        XCTAssertEqual(id, box.id)
        XCTAssertEqual(start.y, box.max.y, accuracy: 1e-4)
        XCTAssertEqual(end.z, box.max.z, accuracy: 1e-4)
        XCTAssertNotNil(vm.pendingAxisPreview)

        // A sketch line, any visible sketch, with its own endpoints.
        vm = try makeViewModel()
        let line = SketchEntity.line(id: UUID(), a: SIMD2(-5, 3), b: SIMD2(5, 3))
        let sketch = addGroundSketch(vm, [line])
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        vm.handle(.tap(ray: down(1, -3.05)))
        XCTAssertEqual(vm.planePickSources.first, .sketchEntity(sketch.id, entity: line.id, side: 0))
        guard case let .edge(a, b, _)? = vm.planePicks.first else { return XCTFail("sketch line") }
        XCTAssertEqual(a, SketchPlane.ground.toWorld(SIMD2(-5, 3)))
        XCTAssertEqual(b, SketchPlane.ground.toWorld(SIMD2(5, 3)))

        // An existing construction axis.
        vm = try makeViewModel()
        let axis = try addAxis(vm, origin: SIMD3(0, 5, 0), direction: SIMD3(1, 0, 0))
        vm.beginAxisTool(.alongEdge)
        vm.handle(.tap(ray: down(2, 0.05)))
        XCTAssertEqual(vm.axisPickSources.first, .constructionAxis(axis.id))

        // The world X axis.
        vm = try makeViewModel()
        vm.beginAxisTool(.alongEdge)
        vm.handle(.tap(ray: down(30, 0.05)))
        XCTAssertEqual(vm.axisPickSources.first, .worldAxis(SIMD3(1, 0, 0)))
        let preview = try XCTUnwrap(vm.pendingAxisPreview)
        XCTAssertGreaterThan(abs(preview.direction.x), 1 - 1e-9)
    }

    func testATapJustOutsideTheSilhouettePicksTheEdge() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm)
        vm.beginAxisTool(.alongEdge)
        let ray = down(box.centre.x + 1, box.max.z + 0.05)
        XCTAssertNil(HitTester.pickBody(ray: ray, in: vm.scene), "the ray misses the body")
        vm.handle(.tap(ray: ray))
        guard case let .edge(start, end)? = vm.axisPicks.first else { return XCTFail("no edge") }
        XCTAssertEqual(start.z, box.max.z, accuracy: 1e-4)
        XCTAssertEqual(end.z, box.max.z, accuracy: 1e-4)
        XCTAssertGreaterThan(abs(end.x - start.x), 9, "the front edge, along X")
        XCTAssertEqual(start.y, box.max.y, accuracy: 1e-4, "the near (top) edge, not the one below it")
    }

    func testAnEdgeBehindABodyIsNotPicked() throws {
        let ray = Ray(origin: SIMD3(0, 0, 0), direction: SIMD3(0, 0, -1))
        func tapped(withBlocker: Bool) throws -> [ConstructionSource] {
            let vm = try makeViewModel()
            let back = try addBox(vm)
            if withBlocker { try addBox(vm, centre: SIMD3(back.max.x, back.centre.y, back.max.z + 20)) }
            vm.beginAxisTool(.alongEdge)
            let shifted = Ray(origin: SIMD3(Float(back.max.x + 0.05), Float(back.centre.y), 100),
                              direction: ray.direction)
            vm.handle(.tap(ray: shifted))
            return vm.axisPickSources
        }
        XCTAssertEqual(try tapped(withBlocker: false).count, 1, "in plain view the edge picks")
        XCTAssertTrue(try tapped(withBlocker: true).isEmpty, "behind another body it does not")
    }

    // MARK: Curve slot

    func testSketchArcCircleAndSplineFillTheCurveSlot() throws {
        let vm = try makeViewModel()
        let circle = SketchEntity.circle(id: UUID(), center: SIMD2(20, 0), radius: 3)
        let arc = SketchEntity.arc(id: UUID(), center: SIMD2(-20, 0), radius: 3, startAngle: 0, endAngle: .pi)
        let spline = SketchEntity.spline(id: UUID(), points: [SIMD2(0, 20), SIMD2(5, 25), SIMD2(10, 20), SIMD2(15, 25)],
                                         closed: false)
        let sketch = addGroundSketch(vm, [circle, arc, spline])
        vm.beginPlaneTool(.onCurveAtPoint)
        for (entity, local) in [(circle, SIMD2(23.0, 0)), (arc, SIMD2(-20.0, 3)), (spline, SIMD2(5.0, 25))] {
            let world = SketchPlane.ground.toWorld(local)
            vm.handle(.tap(ray: down(world.x + 0.05, world.z)))
            XCTAssertEqual(vm.planePickSources, [.sketchEntity(sketch.id, entity: entity.id, side: 0)])
            guard case let .curve(points, _)? = vm.planePicks.first else { return XCTFail("\(entity)") }
            XCTAssertGreaterThan(points.count, 3, "\(entity): \(points)")
            XCTAssertNotNil(vm.pendingPlanePreview)
        }
    }

    // MARK: Automatic axis

    func testAutomaticTakesAConstructionPlaneASketchLineAndAnAxis() throws {
        var vm = try makeViewModel()
        let plane = addLevelPlane(vm, y: 10)
        vm.beginAxisTool(.automatic)
        vm.handle(.tap(ray: down(2, 0.6)))
        XCTAssertEqual(vm.axisPickSources, [.constructionPlane(plane.id)])
        XCTAssertEqual(vm.axisConstructionLabel, "Perpendicular to Face")

        vm = try makeViewModel()
        let line = SketchEntity.line(id: UUID(), a: SIMD2(-5, 3), b: SIMD2(5, 3))
        let sketch = addGroundSketch(vm, [line])
        vm.beginAxisTool(.automatic)
        vm.handle(.tap(ray: down(1, -3.03)))
        XCTAssertEqual(vm.axisPickSources, [.sketchEntity(sketch.id, entity: line.id, side: 0)])
        XCTAssertEqual(vm.axisConstructionLabel, "Along Edge")

        vm = try makeViewModel()
        let axis = try addAxis(vm, origin: SIMD3(0, 5, 0), direction: SIMD3(1, 0, 0))
        vm.beginAxisTool(.automatic)
        vm.handle(.tap(ray: down(2, 0.03)))
        XCTAssertEqual(vm.axisPickSources, [.constructionAxis(axis.id)])
    }

    func testAutomaticReachForEdgesStaysTight() throws {
        for (offset, wantsEdge) in [(0.03, true), (0.1, false), (2.0, false)] {
            let vm = try makeViewModel()
            let box = try addBox(vm)
            vm.beginAxisTool(.automatic)
            vm.handle(.tap(ray: down(box.centre.x + 1, box.max.z - offset)))
            switch vm.axisPickSources.first {
            case .bodyEdge?: XCTAssertTrue(wantsEdge, "\(offset) in from the edge")
            case .bodyFace?: XCTAssertFalse(wantsEdge, "\(offset) in from the edge")
            default: XCTFail("\(offset): \(vm.axisPickSources)")
            }
        }
    }

    // MARK: Origin tiles

    func testOriginTilesAreDrawnExactlyWhenTheyCanBePicked() throws {
        func check(_ vm: EditorViewModel, expected: Bool, _ name: String) {
            let drawn = !originTiles(vm).isEmpty
            let pickable = isOrigin(vm.faceReferenceHit(ray: groundRay)?.reference.constructionSource)
            XCTAssertEqual(drawn, expected, "\(name): drawn")
            XCTAssertEqual(pickable, expected, "\(name): pickable")
        }
        let planeWantsFace: Set<PlaneConstruction> = [.offset, .midplane, .parallelToFaceAtPoint]
        for construction in PlaneConstruction.allCases {
            let vm = try makeViewModel()
            vm.beginPlaneTool(construction)
            check(vm, expected: planeWantsFace.contains(construction), construction.rawValue)
        }
        let axisWantsFace: Set<AxisConstruction> = [.twoPlanes, .perpendicularToFaceAtPoint]
        for construction in AxisConstruction.allCases {
            let vm = try makeViewModel()
            vm.beginAxisTool(construction)
            check(vm, expected: axisWantsFace.contains(construction), construction.rawValue)
        }

        // Face picked, point next: the other tiles are neither drawn nor
        // picked; the picked one stays highlighted.
        let vm = try makeViewModel()
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        vm.handle(.tap(ray: groundRay))
        XCTAssertEqual(vm.planePicks.count, 1)
        XCTAssertFalse(vm.originTilesActive)
        XCTAssertEqual(originTiles(vm).count, 1, "only the picked tile, as a highlight")
        XCTAssertNil(vm.faceReferenceHit(ray: frontRay))
    }

    // MARK: Re-tap removes

    func testRetappingAPickedReferenceRemovesIt() throws {
        // Midplane: the same origin plane, tapped elsewhere.
        var vm = try makeViewModel()
        vm.beginPlaneTool(.midplane)
        vm.handle(.tap(ray: groundRay))
        XCTAssertEqual(vm.planePicks.count, 1)
        vm.handle(.tap(ray: groundRayElsewhere))
        XCTAssertTrue(vm.planePicks.isEmpty)
        XCTAssertTrue(vm.planePickSources.isEmpty)

        // Three points: the middle one goes, the others keep their order.
        vm = try makeViewModel()
        let box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginPlaneTool(.threePoints)
        let rays = [down(box.centre.x + 2, box.centre.z + 1.3), down(box.centre.x - 3, box.centre.z + 2.2),
                    down(box.centre.x + 1.4, box.centre.z - 3)]
        for ray in rays { vm.handle(.tap(ray: ray)) }
        XCTAssertEqual(vm.planePicks.count, 3)
        let first = vm.planePicks[0], last = vm.planePicks[2]
        vm.handle(.tap(ray: rays[1]))
        XCTAssertEqual(vm.planePicks, [first, last])

        // Axis Through 2 Planes.
        vm = try makeViewModel()
        vm.beginAxisTool(.twoPlanes)
        vm.handle(.tap(ray: groundRay))
        vm.handle(.tap(ray: groundRayElsewhere))
        XCTAssertTrue(vm.axisPicks.isEmpty)

        // Automatic: the same face, tapped at another spot.
        vm = try makeViewModel()
        let other = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginAxisTool(.automatic)
        vm.handle(.tap(ray: down(other.centre.x + 2, other.centre.z + 1)))
        XCTAssertEqual(vm.axisPicks.count, 1)
        vm.handle(.tap(ray: down(other.centre.x - 2, other.centre.z - 1)))
        XCTAssertTrue(vm.axisPicks.isEmpty)
        XCTAssertNil(vm.pendingAxisPreview)
    }

    func testATapForTheNextSlotKindFillsItInsteadOfRemoving() throws {
        // Parallel to Face at Point: the face, then a point on that face.
        var vm = try makeViewModel()
        var box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        let onTop = down(box.centre.x + 2, box.centre.z + 1.3)
        vm.handle(.tap(ray: onTop))
        vm.handle(.tap(ray: onTop))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.face, .point])

        // Perpendicular to Edge at Point: the edge, then a point on it.
        vm = try makeViewModel()
        box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        let nearEdge = down(box.centre.x + 1.3, box.max.z - 0.03)
        vm.handle(.tap(ray: nearEdge))
        vm.handle(.tap(ray: nearEdge))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .point])

        // Through Edge at Angle: the edge, then the face beside it.
        vm = try makeViewModel()
        box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: down(box.centre.x + 1.3, box.max.z - 0.03)))
        vm.handle(.tap(ray: down(box.centre.x + 1.3, box.centre.z)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .face])

        // Offset Plane: a re-tap of its reference changes nothing.
        vm = try makeViewModel()
        vm.beginPlaneTool(.offset)
        vm.handle(.tap(ray: groundRay))
        let reference = vm.planeOffsetReference
        vm.handle(.tap(ray: groundRay))
        XCTAssertEqual(vm.planePicks.count, 1)
        XCTAssertEqual(vm.planeOffsetReference, reference)
    }

    // MARK: Delete or hide drops picks

    func testHidingOrDeletingAPlaneOrBodyDropsOnlyItsPick() throws {
        let planeChanges: [(String, (EditorViewModel, ConstructionPlaneID) -> Void)] = [
            ("hide", { $0.setItemHidden(.plane($1), hidden: true) }),
            ("delete", { $0.deleteItem(.plane($1)) }),
        ]
        for (name, change) in planeChanges {
            let vm = try makeViewModel()
            let plane = addLevelPlane(vm, y: 10)
            vm.beginPlaneTool(.midplane)
            vm.handle(.tap(ray: down(2, 0.6)))
            vm.handle(.tap(ray: frontRay))
            XCTAssertEqual(vm.planePickSources.first, .constructionPlane(plane.id))
            XCTAssertEqual(vm.planePicks.count, 2)
            change(vm, plane.id)
            XCTAssertEqual(vm.planePicks.count, 1, name)
            XCTAssertTrue(isOrigin(vm.planePickSources.first), "\(name): the tile stays in the first slot")
            XCTAssertNil(vm.pendingPlanePreview)
        }

        let vm = try makeViewModel()
        let box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginPlaneTool(.midplane)
        vm.handle(.tap(ray: down(box.centre.x + 2, box.centre.z + 1)))
        vm.handle(.tap(ray: frontRay))
        XCTAssertEqual(vm.planePicks.count, 2)
        vm.setItemHidden(.body(box.id), hidden: true)
        XCTAssertEqual(vm.planePicks.count, 1)
        XCTAssertTrue(isOrigin(vm.planePickSources.first))
    }

    func testHidingOrDeletingASketchClearsPicksThatNoLongerFitTheSlots() throws {
        let changes: [(String, (EditorViewModel, SketchID) -> Void)] = [
            ("hide", { $0.setItemHidden(.sketch($1), hidden: true) }),
            ("delete", { $0.deleteItem(.sketch($1)) }),
        ]
        for (name, change) in changes {
            let vm = try makeViewModel()
            let sketch = addGroundSketch(vm, [.line(id: UUID(), a: SIMD2(-5, 3), b: SIMD2(5, 3))])
            vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
            vm.handle(.tap(ray: down(1, -3.05)))
            vm.handle(.tap(ray: down(1, -3.0)))
            XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .point], name)
            change(vm, sketch.id)
            XCTAssertTrue(vm.planePicks.isEmpty, "\(name): a point can't sit in the edge slot")
            XCTAssertTrue(vm.planePickSources.isEmpty, name)
            XCTAssertEqual(vm.mode, .pickingPlaneReferences, name)
        }
    }

    func testHidingOrDeletingAnAxisDropsItsPick() throws {
        let changes: [(String, (EditorViewModel, ConstructionAxisID) -> Void)] = [
            ("hide", { $0.setAxisHidden($1, hidden: true) }),
            ("delete", { $0.deleteAxis($1) }),
        ]
        for (name, change) in changes {
            let vm = try makeViewModel()
            let axis = try addAxis(vm, origin: SIMD3(0, 5, 0), direction: SIMD3(1, 0, 0))
            vm.beginAxisTool(.alongEdge)
            vm.handle(.tap(ray: down(2, 0.05)))
            XCTAssertEqual(vm.axisPicks.count, 1)
            change(vm, axis.id)
            XCTAssertTrue(vm.axisPicks.isEmpty, name)
            XCTAssertNil(vm.pendingAxisPreview, name)
        }
    }

    func testHidingOrDeletingAFolderDropsItsItemsPicks() throws {
        let changes: [(String, (EditorViewModel, ItemFolderID) -> Void)] = [
            ("hide folder", { $0.setItemFolderHidden($1, hidden: true) }),
            ("delete folder", { $0.deleteItemFolderAndItems($1) }),
        ]
        for (name, change) in changes {
            let vm = try makeViewModel()
            let plane = addLevelPlane(vm, y: 10)
            let folder = vm.createItemFolder(containing: [.plane(plane.id)])
            vm.beginAxisTool(.twoPlanes)
            vm.handle(.tap(ray: down(2, 0.6)))
            XCTAssertEqual(vm.axisPickSources, [.constructionPlane(plane.id)])
            change(vm, folder)
            XCTAssertTrue(vm.axisPicks.isEmpty, name)
        }
    }

    // MARK: Seeding from the selection

    private func selectTopFace(_ vm: EditorViewModel, _ box: Box) {
        for _ in 0..<2 where vm.mode != .faceSelected(box.id) {
            vm.handle(.tap(ray: down(box.centre.x + 2, box.centre.z + 1)))
        }
    }

    func testASelectedFaceSeedsTheFirstSlotWhenItFits() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm, centre: SIMD3(40, 5, 0))
        selectTopFace(vm, box)
        XCTAssertEqual(vm.mode, .faceSelected(box.id))
        vm.beginPlaneTool(.midplane)
        guard case .bodyFace(box.id, _, _)? = vm.planePickSources.first else {
            return XCTFail("midplane: \(vm.planePickSources)")
        }
        XCTAssertFalse(vm.scene.profileFills.isEmpty, "highlighted like a tap")

        vm.cancelPlaneTool()
        selectTopFace(vm, box)
        vm.beginAxisTool(.automatic)
        XCTAssertTrue(vm.selection.isEmpty, "the selection gives way to the tool")
        guard case .bodyFace(box.id, _, _)? = vm.axisPickSources.first,
              case let .planarFace(_, normal)? = vm.axisPicks.first else {
            return XCTFail("automatic: \(vm.axisPickSources)")
        }
        XCTAssertEqual(normal.y, 1, accuracy: 1e-6)
        XCTAssertNotNil(vm.pendingAxisPreview)

        vm.cancelAxisTool()
        selectTopFace(vm, box)
        vm.beginAxisTool(.alongEdge)
        XCTAssertTrue(vm.axisPicks.isEmpty, "a face doesn't fit an edge slot")
    }

    func testASelectedPlaneSeeds() throws {
        let vm = try makeViewModel()
        let plane = addLevelPlane(vm, y: 10)
        vm.selectedPlaneID = plane.id
        vm.beginAxisTool(.twoPlanes)
        XCTAssertEqual(vm.axisPickSources, [.constructionPlane(plane.id)])

        vm.cancelAxisTool()
        vm.selectedPlaneID = plane.id
        vm.beginPlaneTool(.offset)
        XCTAssertEqual(vm.planeOffsetReference?.source, .constructionPlane(plane.id))
        XCTAssertNotNil(vm.pullArrowState)
    }

    func testABlendEdgeSeedsButNotFromAHistoryStep() throws {
        func armed(editing: Bool) throws -> (EditorViewModel, Box) {
            let vm = try makeViewModel()
            let box = try addBox(vm)
            let body = try XCTUnwrap(vm.session.document.body(with: box.id))
            let edge = try XCTUnwrap(EdgeTopology.selectableEdges(from: body.render).first {
                abs($0.direction.x) > 0.999
            })
            vm.mode = .pickingBlendEdges(.fillet)
            vm.blendBodyID = box.id
            vm.blendSelectedEdges = [edge]
            if editing { vm.blendEditingFeature = FeatureID() }
            return (vm, box)
        }
        var (vm, box) = try armed(editing: false)
        vm.beginAxisTool(.alongEdge)
        guard case .bodyEdge(box.id, _, _)? = vm.axisPickSources.first,
              case let .edge(start, end)? = vm.axisPicks.first else {
            return XCTFail("axis: \(vm.axisPickSources)")
        }
        XCTAssertEqual(abs(end.x - start.x), 10, accuracy: 1e-3)

        (vm, box) = try armed(editing: false)
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge])

        (vm, box) = try armed(editing: false)
        vm.beginPlaneTool(.onCurveAtPoint)
        XCTAssertEqual(vm.planePicks.map(\.kind), [.curve])

        (vm, _) = try armed(editing: true)
        vm.beginAxisTool(.alongEdge)
        XCTAssertTrue(vm.axisPicks.isEmpty, "a blend step open from History seeds nothing")
    }

    // MARK: Cylinder and cone axes

    /// A solid of revolution about local +Y: base radius `r0` at y = 0,
    /// top radius `r1` at y = `height` (0 for a pointed cone).
    private func revolvedBody(r0: Double, r1: Double, height: Double, exact: Bool,
                              transform: Transform3D, degrees: Double = 360) throws -> Body {
        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        var entities: [SketchEntity] = [
            .line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(r0, 0)),
            .line(id: UUID(), a: SIMD2(r0, 0), b: SIMD2(r1, height)),
        ]
        if r1 > 0 { entities.append(.line(id: UUID(), a: SIMD2(r1, height), b: SIMD2(0, height))) }
        entities.append(.line(id: UUID(), a: SIMD2(0, height), b: SIMD2(0, 0)))
        let sketch = Sketch(plane: plane, entities: entities)
        let profile = try XCTUnwrap(ProfileDetector.profiles(at: SIMD2(r0 / 4, height / 4), in: sketch).first)
        var body: Body
        if exact {
            let brep = try XCTUnwrap(OCCTKernel.revolveSolid(
                outer: profile, holes: [], plane: plane, axisOrigin: .zero,
                axisDirection: SIMD3(0, 1, 0), angleRadians: degrees * .pi / 180))
            body = try XCTUnwrap(STEPKit.body(from: brep, name: "Revolved", revision: 1))
            XCTAssertNotNil(body.brep)
        } else {
            let mesh = KernelOps.revolve(profile: profile, in: plane,
                                         axis: RevolveAxis(point: .zero, direction: SIMD2(0, 1)), angle: degrees)
            body = Body(name: "Revolved", euclidMesh: mesh, revision: 1)
            XCTAssertNil(body.brep)
        }
        body.transform = transform
        return body
    }

    func testCylinderAndConeAxesOnAMovedRotatedScaledBody() throws {
        let transform = Transform3D(
            translation: SIMD3(30, -5, 12),
            rotation: simd_quatd(angle: 0.7, axis: simd_normalize(SIMD3(1, 1, 0))),
            scale: 1.7)
        let height = 10.0
        // (name, base radius, top radius)
        let shapes: [(String, Double, Double)] = [
            ("cylinder", 5, 5),
            ("shallow 10° cone", height * tan(10 * Double.pi / 180), 0),
            ("45° cone", height, 0),
            ("60° cone", height * tan(60 * Double.pi / 180), 0),
        ]
        let worldAxis = transform.rotation.act(SIMD3<Double>(0, 1, 0))
        let worldCentre = transform.applying(to: SIMD3<Double>(0, height / 2, 0))
        for (name, r0, r1) in shapes {
            for exact in [true, false] {
                for construction in [AxisConstruction.cylinder, .automatic] {
                    let label = "\(name), \(exact ? "exact" : "mesh"), \(construction.rawValue)"
                    let vm = try makeViewModel()
                    let body = try revolvedBody(r0: r0, r1: r1, height: height, exact: exact,
                                                transform: transform)
                    vm.session.perform(AddBodyCommand(body: body))
                    vm.beginAxisTool(construction)
                    // On the side at half height, from outside along its normal.
                    let phi = 0.3
                    let radius = (r0 + r1) / 2
                    let side = simd_normalize(SIMD2(height, r0 - r1))
                    let local = SIMD3(radius * cos(phi), height / 2, radius * sin(phi))
                    let normal = SIMD3(side.x * cos(phi), side.y, side.x * sin(phi))
                    let p = transform.applying(to: local)
                    let n = transform.rotation.act(normal)
                    vm.handle(.tap(ray: Ray(origin: SIMD3<Float>(p + n * 40), direction: SIMD3<Float>(-n))))
                    guard case let .cylindrical(origin, direction, _)? = vm.axisPicks.first else {
                        XCTFail("\(label): \(vm.axisPicks)")
                        continue
                    }
                    let tolerance = exact ? 1e-3 : 0.05
                    XCTAssertGreaterThan(abs(simd_dot(simd_normalize(direction), worldAxis)),
                                         1 - (exact ? 1e-6 : 1e-3), label)
                    XCTAssertLessThan(simd_length(origin - worldCentre), tolerance * transform.scale,
                                      "\(label): centred on the face's extent: \(origin) vs \(worldCentre)")
                    guard case .bodyFace(body.id, _, _)? = vm.axisPickSources.first else {
                        XCTFail("\(label): \(vm.axisPickSources)")
                        continue
                    }
                }
            }
        }
    }

    // MARK: Where the tapped spot counts

    func testAFaceAtAPointMovesOnASecondSpotAndGoesOnTheSame() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        vm.handle(.tap(ray: down(box.centre.x + 2, box.centre.z + 1.3)))
        let elsewhere = down(box.centre.x - 3, box.centre.z - 2.2)
        vm.handle(.tap(ray: elsewhere))
        guard case let .planarFace(origin, _)? = vm.axisPicks.first else { return XCTFail("moved away") }
        XCTAssertEqual(vm.axisPicks.count, 1)
        XCTAssertEqual(origin.x, box.centre.x - 3, accuracy: 1e-3, "the axis moved to the new spot")
        XCTAssertEqual(vm.pendingAxisPreview?.origin.x ?? 0, box.centre.x - 3, accuracy: 1e-3)
        vm.handle(.tap(ray: elsewhere))
        XCTAssertTrue(vm.axisPicks.isEmpty, "the same spot removes it")
    }

    func testACurveAtAPointMovesFromWhereItIsNow() throws {
        let vm = try makeViewModel()
        addGroundSketch(vm, [.circle(id: UUID(), center: SIMD2(20, 0), radius: 3)])
        vm.beginPlaneTool(.onCurveAtPoint)
        let east = down(23.05, 0), north = down(20, -3.05)
        vm.handle(.tap(ray: east))
        let fraction = vm.planeCurveFraction
        vm.handle(.tap(ray: north))
        XCTAssertEqual(vm.planePicks.count, 1)
        XCTAssertNotEqual(vm.planeCurveFraction, fraction, accuracy: 1e-3, "moved along the curve")
        vm.planeCurveFraction = fraction // typed back to the east spot
        vm.handle(.tap(ray: north))
        XCTAssertEqual(vm.planePicks.count, 1, "north is no longer where it sits: it moves there")
        vm.handle(.tap(ray: north))
        XCTAssertTrue(vm.planePicks.isEmpty, "now the same spot removes it")
    }

    func testAFullReferenceAndPointMovesThePoint() throws {
        // Parallel to Face at Point.
        var vm = try makeViewModel()
        var box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginPlaneTool(.parallelToFaceAtPoint)
        let a = down(box.centre.x + 2, box.centre.z + 1.3)
        vm.handle(.tap(ray: a))
        vm.handle(.tap(ray: a))
        let face = vm.planePicks[0]
        vm.handle(.tap(ray: down(box.centre.x - 3, box.centre.z - 2.2)))
        XCTAssertEqual(vm.planePicks.count, 2)
        XCTAssertEqual(vm.planePicks[0], face, "the face is kept")
        guard case let .point(p) = vm.planePicks[1] else { return XCTFail("point") }
        XCTAssertEqual(p.x, box.centre.x - 3, accuracy: 1e-3)

        // Perpendicular to Edge at Point.
        vm = try makeViewModel()
        box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginPlaneTool(.perpendicularToEdgeAtPoint)
        vm.handle(.tap(ray: down(box.centre.x + 1.3, box.max.z - 0.03)))
        vm.handle(.tap(ray: down(box.centre.x + 1.3, box.max.z - 0.03)))
        let edge = vm.planePicks[0]
        vm.handle(.tap(ray: down(box.centre.x - 3.3, box.max.z - 0.03)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge, .point])
        XCTAssertEqual(vm.planePicks[0], edge)
        guard case let .point(q) = vm.planePicks[1] else { return XCTFail("point") }
        XCTAssertEqual(q.x, box.centre.x - 3.3, accuracy: 0.1)

        // Through Edge at Angle keeps plain removal.
        vm = try makeViewModel()
        box = try addBox(vm, centre: SIMD3(40, 5, 0))
        vm.beginPlaneTool(.throughEdgeAtAngle)
        vm.handle(.tap(ray: down(box.centre.x + 1.3, box.max.z - 0.03)))
        vm.handle(.tap(ray: down(box.centre.x + 1.3, box.centre.z)))
        vm.handle(.tap(ray: down(box.centre.x - 2, box.centre.z - 1)))
        XCTAssertEqual(vm.planePicks.map(\.kind), [.edge])
    }

    // MARK: Lines hidden behind a surface

    func testAnAxisInsideACylinderGivesWayToItsFaceInAutomatic() throws {
        let transform = Transform3D()
        for (construction, wantsAxis, orthographic) in [
            (AxisConstruction.automatic, false, false), (.alongEdge, true, false), (.automatic, false, true),
        ] {
            let vm = try makeViewModel()
            vm.orthographicEnabled = orthographic
            let body = try revolvedBody(r0: 5, r1: 5, height: 10, exact: true, transform: transform)
            vm.session.perform(AddBodyCommand(body: body))
            let inside = try addAxis(vm, origin: SIMD3(0, 5, 0), direction: SIMD3(0, 1, 0))
            vm.beginAxisTool(construction)
            vm.handle(.tap(ray: Ray(origin: SIMD3(40, 5, 0.05), direction: SIMD3(-1, 0, 0))))
            if wantsAxis {
                XCTAssertEqual(vm.axisPickSources, [.constructionAxis(inside.id)],
                               "an explicit edge slot still reaches a hidden axis when nothing else is near")
            } else {
                guard case .bodyFace? = vm.axisPickSources.first else {
                    return XCTFail("automatic: \(vm.axisPickSources)")
                }
            }
        }
    }

    // MARK: Mesh-only straight runs

    func testAMeshRoundedRectangleKeepsItsFlatRunButNotACircleFacet() throws {
        var vm = try makeViewModel()
        let mesh = Euclid.Mesh.extrude(.roundedRectangle(width: 20, height: 10, radius: 2, detail: 8), depth: 6)
        let plate = Body(name: "Plate", euclidMesh: mesh, revision: 1)
        XCTAssertNil(plate.brep)
        vm.session.perform(AddBodyCommand(body: plate))
        let top = Double(plate.render.localAABB.max.y), front = Double(plate.render.localAABB.max.z)
        vm.beginAxisTool(.alongEdge)
        vm.handle(.tap(ray: Ray(origin: SIMD3(1, Float(top - 0.03), 50), direction: SIMD3(0, 0, -1))))
        guard case let .edge(start, end)? = vm.axisPicks.first else { return XCTFail("flat run refused") }
        XCTAssertEqual(abs(end.x - start.x), 16, accuracy: 0.05)
        XCTAssertEqual(start.z, front, accuracy: 1e-3)

        vm = try makeViewModel()
        let cylinder = try revolvedBody(r0: 5, r1: 5, height: 10, exact: false, transform: Transform3D())
        vm.session.perform(AddBodyCommand(body: cylinder))
        vm.beginAxisTool(.alongEdge)
        vm.handle(.tap(ray: down(4.97 * cos(0.3), 4.97 * sin(0.3))))
        XCTAssertTrue(vm.axisPicks.isEmpty, "one facet of a round rim is not a straight edge")
    }

    // MARK: Review findings

    /// Taps the side of a revolved body at half height from outside,
    /// trying both sides of the profile plane (a partial revolve covers one).
    private func tapSide(_ vm: EditorViewModel, r0: Double, r1: Double, height: Double, phi: Double) {
        let side = simd_normalize(SIMD2(height, r0 - r1))
        let radius = (r0 + r1) / 2
        for sign in [1.0, -1.0] where vm.axisPicks.isEmpty {
            let local = SIMD3(radius * cos(phi), height / 2, sign * radius * sin(phi))
            let normal = SIMD3(side.x * cos(phi), side.y, sign * side.x * sin(phi))
            vm.handle(.tap(ray: Ray(origin: SIMD3<Float>(local + normal * 40), direction: SIMD3<Float>(-normal))))
        }
    }

    func testMeshPartialShallowConesKeepTheirTrueAxis() throws {
        let height = 5.0
        // (label, half-angle, revolve degrees); cylinders at 0°.
        let cases: [(String, Double, Double)] = [
            ("quarter 5° cone", 5, 90), ("half 10° cone", 10, 180),
            ("full cylinder", 0, 360), ("quarter cylinder", 0, 90),
        ]
        for (label, degrees, sweep) in cases {
            let vm = try makeViewModel()
            let r1 = 10 - height * tan(degrees * .pi / 180)
            let body = try revolvedBody(r0: 10, r1: r1, height: height, exact: false,
                                        transform: Transform3D(), degrees: sweep)
            vm.session.perform(AddBodyCommand(body: body))
            vm.beginAxisTool(.cylinder)
            tapSide(vm, r0: 10, r1: r1, height: height, phi: sweep / 2 * .pi / 180)
            guard case let .cylindrical(origin, direction, _)? = vm.axisPicks.first else {
                XCTFail("\(label): \(vm.axisPicks)")
                continue
            }
            let tilt = acos(min(1, abs(simd_dot(simd_normalize(direction), SIMD3(0, 1, 0))))) * 180 / .pi
            XCTAssertLessThan(tilt, 0.5, "\(label): axis tilted \(tilt)°")
            XCTAssertLessThan(simd_length(SIMD2(origin.x, origin.z)), 0.05, "\(label): through the true axis")
        }
    }

    func testKernelSurfaceDecision() {
        XCTAssertEqual(EditorViewModel.kernelRoundAxis(.cylinder(point: .zero, axis: SIMD3(0, 1, 0), radius: 2)),
                       .axis(.zero, SIMD3(0, 1, 0)))
        XCTAssertEqual(EditorViewModel.kernelRoundAxis(
            .cone(apex: SIMD3(1, 2, 3), axis: SIMD3(0, 0, 1), semiAngle: 0.3, referenceRadius: 1)),
                       .axis(SIMD3(1, 2, 3), SIMD3(0, 0, 1)))
        XCTAssertEqual(EditorViewModel.kernelRoundAxis(.plane(origin: .zero, normal: SIMD3(0, 1, 0))), .notRound)
        XCTAssertEqual(EditorViewModel.kernelRoundAxis(.sphere(center: .zero, radius: 1)), .notRound)
        XCTAssertEqual(EditorViewModel.kernelRoundAxis(.other), .unknown,
                       "a cylinder stored as a general surface goes on to the mesh fit")
    }

    func testABRepTorusIsStillRefused() throws {
        let vm = try makeViewModel()
        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let sketch = Sketch(plane: plane, entities: [.circle(id: UUID(), center: SIMD2(10, 5), radius: 2)])
        let profile = try XCTUnwrap(ProfileDetector.profiles(at: SIMD2(10, 5), in: sketch).first)
        let brep = try XCTUnwrap(OCCTKernel.revolveSolid(
            outer: profile, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: SIMD3(0, 1, 0), angleRadians: 2 * .pi))
        let body = try XCTUnwrap(STEPKit.body(from: brep, name: "Torus", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        for construction in [AxisConstruction.cylinder, .automatic] {
            vm.beginAxisTool(construction)
            vm.handle(.tap(ray: Ray(origin: SIMD3(50, 5, 0.3), direction: SIMD3(-1, 0, 0))))
            for pick in vm.axisPicks {
                if case .cylindrical = pick { XCTFail("\(construction): a torus has no axis here") }
            }
        }
    }

    func testTheNearLineWinsWhereTwoMeetOnScreen() throws {
        // A box's top front edge over its bottom front edge, in the edge and
        // curve slots; a cylinder's top rim over its bottom rim.
        for construction in [PlaneConstruction.perpendicularToEdgeAtPoint, .onCurveAtPoint] {
            let vm = try makeViewModel()
            let box = try addBox(vm)
            vm.beginPlaneTool(construction)
            vm.handle(.tap(ray: down(box.centre.x + 1, box.max.z + 0.05)))
            let points: [SIMD3<Double>]
            switch vm.planePicks.first {
            case let .edge(a, b, _)?: points = [a, b]
            case let .curve(p, _)?: points = p
            default: XCTFail("\(construction): \(vm.planePicks)"); continue
            }
            for p in points { XCTAssertEqual(p.y, box.max.y, accuracy: 1e-4, "\(construction)") }
        }
        let vm = try makeViewModel()
        let body = try revolvedBody(r0: 5, r1: 5, height: 10, exact: true, transform: Transform3D())
        vm.session.perform(AddBodyCommand(body: body))
        vm.beginPlaneTool(.onCurveAtPoint)
        vm.handle(.tap(ray: down(5.05, 0)))
        guard case let .curve(points, _)? = vm.planePicks.first else { return XCTFail("rim: \(vm.planePicks)") }
        for p in points { XCTAssertEqual(p.y, 10, accuracy: 1e-3, "the top rim") }
    }

    func testAnEdgeOnAFaceTiltedFromTheViewStaysVisible() throws {
        let angle = 20.0 * .pi / 180
        let view = SIMD3<Double>(0, -sin(angle), -cos(angle))
        for orthographic in [false, true] {
            // A body edge, 30 inside its far edge in the edge slot.
            var vm = try makeViewModel()
            vm.orthographicEnabled = orthographic
            var box = try addBox(vm)
            vm.beginAxisTool(.alongEdge)
            var target = SIMD3(box.centre.x + 1, box.max.y, box.min.z + 0.3)
            vm.handle(.tap(ray: Ray(origin: SIMD3<Float>(target - view * 50), direction: SIMD3<Float>(view))))
            guard case let .edge(a, b)? = vm.axisPicks.first else {
                XCTFail("ortho \(orthographic): \(vm.axisPickSources)")
                continue
            }
            XCTAssertEqual(a.z, box.min.z, accuracy: 1e-4)
            XCTAssertEqual(b.y, box.max.y, accuracy: 1e-4)

            // A sketch line on that face, in automatic, 0.1 inside it.
            vm = try makeViewModel()
            vm.orthographicEnabled = orthographic
            box = try addBox(vm)
            let line = SketchEntity.line(id: UUID(), a: SIMD2(box.min.x, -box.min.z), b: SIMD2(box.max.x, -box.min.z))
            let sketch = Sketch(plane: .offsetGround(y: box.max.y), entities: [line])
            vm.session.perform(AddSketchCommand(sketch: sketch))
            vm.beginAxisTool(.automatic)
            target = SIMD3(box.centre.x + 1, box.max.y, box.min.z + 0.1)
            vm.handle(.tap(ray: Ray(origin: SIMD3<Float>(target - view * 50), direction: SIMD3<Float>(view))))
            XCTAssertEqual(vm.axisPickSources, [.sketchEntity(sketch.id, entity: line.id, side: 0)],
                           "ortho \(orthographic)")
        }
    }

    func testARefusedRimIsWalkedOnceOnADenseMesh() throws {
        var parts: [Euclid.Mesh] = [Euclid.Mesh.cylinder(radius: 5, height: 10, slices: 200)]
        // A straight edge just beyond the rim.
        parts.append(Euclid.Mesh.cube(center: Vector(6.2, 4, 0), size: Vector(2, 2, 2)))
        for i in 0..<850 {
            parts.append(Euclid.Mesh.cube(center: Vector(Double(60 + 3 * (i % 30)), 0, Double(3 * (i / 30))),
                                          size: Vector(1, 1, 1)))
        }
        let body = Body(name: "Dense", euclidMesh: Euclid.Mesh.merge(parts), revision: 1)
        XCTAssertGreaterThan(EdgeTopology.selectableEdges(from: body.render).count, 9_000)
        let vm = try makeViewModel()
        vm.session.perform(AddBodyCommand(body: body))
        vm.beginAxisTool(.alongEdge)
        let before = vm.constructionChainWalks
        let started = Date()
        // Off the world X axis, which would otherwise be under the tap.
        vm.handle(.tap(ray: down(5.05, 0.5)))
        print("Dense mesh tap: \(Date().timeIntervalSince(started) * 1000) ms")
        XCTAssertLessThanOrEqual(vm.constructionChainWalks - before, 4, "the rim is walked once, not per facet")
        guard case let .edge(a, b)? = vm.axisPicks.first else { return XCTFail("\(vm.axisPickSources)") }
        XCTAssertEqual(a.x, 5.2, accuracy: 1e-3, "the cube's edge beyond the rim")
        XCTAssertEqual(abs(b.z - a.z), 2, accuracy: 1e-3)
    }

    func testCloseCornersStayTwoPicks() throws {
        // A 0.1 thick wall: its two top corners are closer than 16 pt.
        func wall(_ vm: EditorViewModel) throws -> Body {
            let body = try XCTUnwrap(STEPKit.body(
                from: try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 0.1, depth: 10, height: 10),
                                                              placement: Transform3D(translation: SIMD3(40, 0, 0)))),
                name: "Wall", revision: 1))
            vm.session.perform(AddBodyCommand(body: body))
            return body
        }
        var vm = try makeViewModel()
        var body = try wall(vm)
        var lo = SIMD3<Double>(body.render.localAABB.min), hi = SIMD3<Double>(body.render.localAABB.max)
        vm.beginAxisTool(.twoPoints)
        let cornerA = down(lo.x, hi.z), cornerB = down(hi.x, hi.z)
        vm.handle(.tap(ray: cornerA))
        vm.handle(.tap(ray: cornerB))
        XCTAssertEqual(vm.axisPicks.count, 2, "a second corner is a second point")
        vm.handle(.tap(ray: cornerB))
        XCTAssertEqual(vm.axisPicks.count, 1, "the same corner again removes it")

        vm = try makeViewModel()
        body = try wall(vm)
        lo = SIMD3<Double>(body.render.localAABB.min); hi = SIMD3<Double>(body.render.localAABB.max)
        vm.beginPlaneTool(.threePoints)
        vm.handle(.tap(ray: down(lo.x, hi.z)))
        vm.handle(.tap(ray: down(hi.x, hi.z)))
        vm.handle(.tap(ray: down(lo.x, lo.z)))
        XCTAssertEqual(vm.planePicks.count, 3)
        XCTAssertNotNil(vm.pendingPlanePreview)
    }

    func testHiddenSelectionsDoNotSeed() throws {
        // A hidden plane, directly and through its folder.
        for viaFolder in [false, true] {
            let vm = try makeViewModel()
            let plane = addLevelPlane(vm, y: 10)
            if viaFolder {
                vm.setItemFolderHidden(vm.createItemFolder(containing: [.plane(plane.id)]), hidden: true)
            } else {
                vm.setItemHidden(.plane(plane.id), hidden: true)
            }
            vm.mode = .idle
            vm.selectedPlaneID = plane.id
            vm.beginAxisTool(.twoPlanes)
            XCTAssertTrue(vm.axisPicks.isEmpty, "folder \(viaFolder)")
        }
        // A face of a hidden body.
        var vm = try makeViewModel()
        let box = try addBox(vm, centre: SIMD3(40, 5, 0))
        selectTopFace(vm, box)
        XCTAssertEqual(vm.mode, .faceSelected(box.id))
        vm.session.perform(SetItemVisibilityCommand(item: .body(box.id), isHidden: true))
        vm.beginPlaneTool(.midplane)
        XCTAssertTrue(vm.planePicks.isEmpty, "hidden body face")
        // An edge of a hidden body.
        vm = try makeViewModel()
        let other = try addBox(vm)
        let body = try XCTUnwrap(vm.session.document.body(with: other.id))
        vm.mode = .pickingBlendEdges(.fillet)
        vm.blendBodyID = other.id
        vm.blendSelectedEdges = [try XCTUnwrap(EdgeTopology.selectableEdges(from: body.render).first {
            abs($0.direction.x) > 0.999 })]
        vm.session.perform(SetItemVisibilityCommand(item: .body(other.id), isHidden: true))
        vm.beginAxisTool(.alongEdge)
        XCTAssertTrue(vm.axisPicks.isEmpty, "hidden body edge")
    }

    // MARK: Second review

    func testARimSeenSideOnIsTakenByItsVisibleHalf() throws {
        // Straight at the side, both halves of each rim fall on one line on
        // screen; from slightly above, the bottom rim's back half passes
        // nearer the tap than its front half but lies behind the cylinder.
        for degrees in [0.0, 1.0] {
            for (y, name) in [(10.0, "top"), (0.0, "bottom")] {
                for x in [-2.3, 0.4, 3.1] {
                    let vm = try makeViewModel()
                    vm.orthographicEnabled = true
                    vm.session.perform(AddBodyCommand(body: try revolvedBody(
                        r0: 5, r1: 5, height: 10, exact: true, transform: Transform3D())))
                    vm.beginPlaneTool(.onCurveAtPoint)
                    let a = degrees * .pi / 180
                    let view = SIMD3<Double>(0, -sin(a), -cos(a))
                    let target = SIMD3(x, y, 0) // screen height between the halves
                    vm.handle(.tap(ray: Ray(origin: SIMD3<Float>(target - view * 50), direction: SIMD3<Float>(view))))
                    let label = "\(name) rim, \(degrees)°, x \(x)"
                    guard case let .curve(points, at)? = vm.planePicks.first else {
                        XCTFail("\(label): refused"); continue
                    }
                    for p in points { XCTAssertEqual(p.y, y, accuracy: 1e-3, label) }
                    XCTAssertEqual(at.x, x, accuracy: 0.2, label)
                    if name == "bottom" || degrees == 0 { XCTAssertGreaterThan(at.z, 0, "\(label): the front half") }
                }
            }
        }
    }

    func testRetappingACornerFromAnotherAngleRemovesIt() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm, centre: SIMD3(40.123, 5.037, 0.271))
        let corner = SIMD3(box.max.x, box.max.y, box.max.z)
        func tap(_ inward: Double, _ view: SIMD3<Double>) {
            let target = corner + SIMD3(-inward, 0, -inward * 0.7)
            let u = simd_normalize(view)
            vm.handle(.tap(ray: Ray(origin: SIMD3<Float>(target - u * 73), direction: SIMD3<Float>(u))))
        }
        for i in 1...6 {
            vm.beginAxisTool(.perpendicularToFaceAtPoint)
            tap(0.03, SIMD3(-0.31, -0.83, -0.47))
            XCTAssertEqual(vm.axisPicks.count, 1)
            guard case let .planarFace(origin, _)? = vm.axisPicks.first else { return XCTFail("no pick") }
            XCTAssertLessThan(simd_length(origin - corner), 1e-3, "snapped to the corner")
            tap(0.03 + 0.011 * Double(i), SIMD3(-0.31 - 0.05 * Double(i), -0.83, 0.2))
            XCTAssertTrue(vm.axisPicks.isEmpty, "angle \(i): the same corner removes it")
        }
    }

    func testASnappedSpotIsForgottenWithItsPick() throws {
        let vm = try makeViewModel()
        let box = try addBox(vm, centre: SIMD3(40, 5, 0))
        func snapToCorner() {
            vm.beginAxisTool(.perpendicularToFaceAtPoint)
            vm.handle(.tap(ray: down(box.max.x - 0.03, box.max.z - 0.03)))
            XCTAssertNotNil(vm.axisSnappedSpot)
        }
        snapToCorner()
        vm.clearAxisPicks()
        XCTAssertNil(vm.axisSnappedSpot, "Clear")
        snapToCorner()
        vm.axisConstruction = .alongEdge
        XCTAssertNil(vm.axisSnappedSpot, "another construction")
        snapToCorner()
        vm.cancelAxisTool()
        XCTAssertNil(vm.axisSnappedSpot, "Cancel")

        // A face selected first starts at its centre; a tap there removes it.
        snapToCorner()
        vm.cancelAxisTool()
        selectTopFace(vm, box)
        vm.beginAxisTool(.perpendicularToFaceAtPoint)
        XCTAssertEqual(vm.axisPicks.count, 1, "seeded")
        vm.handle(.tap(ray: down(box.centre.x + 0.02, box.centre.z + 0.01)))
        XCTAssertTrue(vm.axisPicks.isEmpty)
    }

    func testPositionOnARimSaysWhereItWasTapped() throws {
        let vm = try makeViewModel()
        vm.session.perform(AddBodyCommand(body: try revolvedBody(
            r0: 5, r1: 5, height: 10, exact: true, transform: Transform3D(translation: SIMD3(20, 0, 0)))))
        vm.beginPlaneTool(.onCurveAtPoint)
        var positions: [Double] = []
        for i in 0..<8 {
            let a = (Double(i) + 0.4) * .pi / 4
            vm.handle(.tap(ray: down(20 + 5.02 * cos(a), 5.02 * sin(a))))
            XCTAssertEqual(vm.planePicks.count, 1)
            positions.append(vm.planeCurveFraction)
        }
        // An eighth of the way round each time, always in the same direction.
        let steps = (1..<8).map { i -> Double in
            let d = positions[i] - positions[i - 1]
            return d - d.rounded()
        }
        for step in steps { XCTAssertEqual(step, steps[0] < 0 ? -0.125 : 0.125, accuracy: 0.01, "\(positions)") }
    }

    /// A rim or edge selected before the tool starts is the same curve, from
    /// the same start and the same way round, as the one a tap takes.
    func testASelectedRimOrEdgeRunsAsATappedOneDoes() throws {
        let turned = Transform3D(translation: SIMD3(20, 0, 3),
                                 rotation: simd_quatd(angle: 2.1, axis: SIMD3(0, 1, 0)))
        func seeded(_ body: Body, _ edges: [SelectableEdge], _ tool: PlaneConstruction) throws -> EditorViewModel {
            let vm = try makeViewModel()
            vm.session.perform(AddBodyCommand(body: body))
            vm.mode = .pickingBlendEdges(.fillet)
            vm.blendBodyID = body.id
            vm.blendSelectedEdges = edges
            vm.beginPlaneTool(tool)
            return vm
        }
        func tapped(_ body: Body, _ at: SIMD3<Double>, _ tool: PlaneConstruction) throws -> EditorViewModel {
            let vm = try makeViewModel()
            vm.session.perform(AddBodyCommand(body: body))
            vm.beginPlaneTool(tool)
            vm.handle(.tap(ray: down(at.x, at.z)))
            return vm
        }
        for exact in [true, false] {
            let body = try revolvedBody(r0: 5, r1: 5, height: 10, exact: exact, transform: turned)
            let rim = EdgeTopology.selectableEdges(from: body.render).filter {
                $0.start.y > 9.99 && $0.end.y > 9.99
            }
            guard case .curve(let expected, _)? = try tapped(
                body, SIMD3(25.02, 10, 3), .onCurveAtPoint).planePicks.first else { return XCTFail("tap") }
            XCTAssertEqual(expected.count, rim.count + 1)
            for _ in 0..<4 {
                guard case .curve(let points, _)? = try seeded(
                    body, rim.shuffled(), .onCurveAtPoint).planePicks.first else { return XCTFail("seed") }
                XCTAssertEqual(points, expected, "exact: \(exact)")
            }
        }

        // Straight edges: the top ones of a box, exact and mesh.
        for exact in [true, false] {
            let vm = try makeViewModel()
            let box = try addBox(vm)
            var body = try XCTUnwrap(vm.session.document.body(with: box.id))
            if !exact { body = Body(name: "Mesh", euclidMesh: body.euclidMesh(), revision: 1) }
            body.transform = turned
            let edges = EdgeTopology.selectableEdges(from: body.render)
            let top = try XCTUnwrap(edges.map { max($0.start.y, $0.end.y) }.max())
            let matrix = body.transform.matrixFloat
            var compared = 0
            for edge in edges where edge.start.y > top - 0.01 && edge.end.y > top - 0.01 {
                let middle = matrix * SIMD4((edge.start + edge.end) / 2, 1)
                guard case .edge(let a, let b, _)? = try tapped(
                    body, SIMD3(Double(middle.x), 0, Double(middle.z)), .throughEdgeAtAngle).planePicks.first,
                      case .edge(let c, let d, _)? = try seeded(
                    body, [edge], .throughEdgeAtAngle).planePicks.first else { return XCTFail("exact: \(exact)") }
                XCTAssertLessThan(simd_length(a - c) + simd_length(b - d), 1e-3, "exact: \(exact)")
                compared += 1
            }
            XCTAssertEqual(compared, 4)
        }
    }
}
