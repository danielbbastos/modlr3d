//
//  RotateAroundAxisEdgesTests.swift
//  modlr3dTests
//
//  Spec §7 Edges, Crossing, Mesh last resort, Several items atomic commit/failure,
//  redundant item filtering, and stale background preview discard tests.
//

import Euclid
import XCTest
import SwiftData
import simd
@testable import modlr3d

final class RotateAroundAxisEdgesTests: XCTestCase {

    /// See SelectionTests.retainedViewModels: view models leak deliberately.
    @MainActor
    private static var retainedViewModels: [EditorViewModel] = []

    @MainActor
    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Rotate Edges Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retainedViewModels.append(vm)
        return vm
    }

    /// Builds a `20 × 20 × 20` box spanning `x ∈ [offsetX, offsetX + 20], y ∈ [0, 20], z ∈ [0, 20]`.
    private func makeBox20(name: String = "Box20", offsetX: Double = 0) throws -> Body {
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 20, depth: 20, height: 20),
            placement: Transform3D(translation: SIMD3(offsetX + 10, 10, 0))
        ))
        return try XCTUnwrap(STEPKit.body(from: brep, name: name, revision: 1))
    }

    private func topFaceItem(of body: Body) throws -> MixedPick.FaceItem {
        let mesh = body.render
        let normal = SIMD3<Float>(0, 0, 1)
        var best: (offset: Float, triangle: Int)?
        for t in 0..<mesh.triangleCount {
            let a = mesh.positions[Int(mesh.indices[3 * t])]
            let b = mesh.positions[Int(mesh.indices[3 * t + 1])]
            let c = mesh.positions[Int(mesh.indices[3 * t + 2])]
            let cross = simd_cross(b - a, c - a)
            let len = simd_length(cross)
            guard len > 1e-6 else { continue }
            let n = cross / len
            guard simd_dot(n, normal) > 0.999 else { continue }
            let offset = simd_dot(a, normal)
            if offset > (best?.offset ?? -.infinity) {
                best = (offset, t)
            }
        }
        let seed = try XCTUnwrap(best?.triangle, "no top planar face")
        let planar = try XCTUnwrap(FaceTopology.planarFace(in: mesh, seedTriangle: seed))
        return MixedPick.FaceItem(
            bodyID: body.id,
            meshRevision: body.meshRevision,
            triangles: planar.triangles
        )
    }

    private func makeEdgeItem(
        body: Body,
        start: SIMD3<Float>,
        end: SIMD3<Float>
    ) -> MixedPick.EdgeItem {
        MixedPick.EdgeItem(
            bodyID: body.id,
            meshRevision: body.meshRevision,
            edges: [
                SelectableEdge(
                    start: start,
                    end: end,
                    normalA: SIMD3(0, 0, 1),
                    normalB: SIMD3(1, 0, 0),
                    isConvex: true
                ),
            ]
        )
    }

    private func assertExactSolid(
        _ result: RotateAroundAxisBuild.FaceTiltResult,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> BRepHandle {
        switch result {
        case .exact(let handle):
            let health = OCCTKernel.healthReport(for: handle)
            XCTAssertTrue(health.isValid, health.findingsSummary, file: file, line: line)
            return handle
        case .mesh(_, let warning):
            XCTFail("Expected exact solid, got mesh fallback (warning: \(warning ?? "nil"))", file: file, line: line)
            throw XCTSkip("Not an exact solid")
        case .failure(let message):
            XCTFail("Expected exact solid, got failure: \(message)", file: file, line: line)
            throw XCTSkip("Not an exact solid")
        }
    }

    // MARK: - §7 Edges

    func testParallelTopEdgeRotatedUpward120Degrees() throws {
        let box = try makeBox20()
        // Edge along Y at x = 20, z = 20 rotated UP into +Z about x = 0, z = 20.
        // Around -Y = (0, -1, 0), +120° carries (20, y, 20) up to (-10, y, 20 + 10*sqrt(3)).
        let result = RotateAroundAxisBuild.rotateEdge(
            body: box,
            edgePoints: [SIMD3(20, 0, 20), SIMD3(20, 20, 20)],
            axisPoint: SIMD3(0, 0, 20),
            axisDirection: SIMD3(0, -1, 0),
            angleDegrees: 120
        )

        let handle = try assertExactSolid(result)
        XCTAssertEqual(OCCTKernel.volume(handle), 5464.1, accuracy: 1.0)
    }

    func testAdjoiningTopEdgeRotatedUpward15And120Degrees() throws {
        let box = try makeBox20()
        let edgePoints: [SIMD3<Double>] = [SIMD3(0, 20, 20), SIMD3(20, 20, 20)]
        let axisPoint = SIMD3<Double>(0, 0, 20)
        let axisDirection = SIMD3<Double>(0, -1, 0)

        let handle15 = try assertExactSolid(RotateAroundAxisBuild.rotateEdge(
            body: box,
            edgePoints: edgePoints,
            axisPoint: axisPoint,
            axisDirection: axisDirection,
            angleDegrees: 15
        ))
        XCTAssertEqual(OCCTKernel.volume(handle15), 8449.490, accuracy: 0.1)

        let handle120 = try assertExactSolid(RotateAroundAxisBuild.rotateEdge(
            body: box,
            edgePoints: edgePoints,
            axisPoint: axisPoint,
            axisDirection: axisDirection,
            angleDegrees: 120
        ))
        XCTAssertEqual(OCCTKernel.volume(handle120), 6732.051, accuracy: 0.1)
    }

    func testEdgeOnAxisIsRefused() throws {
        let box = try makeBox20()
        let onAxisPoints: [SIMD3<Double>] = [SIMD3(0, 0, 20), SIMD3(0, 20, 20)]
        let offAxisPoints: [SIMD3<Double>] = [SIMD3(20, 0, 20), SIMD3(20, 20, 20)]
        let axisPoint = SIMD3<Double>(0, 0, 20)
        let axisDirection = SIMD3<Double>(0, 1, 0)

        XCTAssertTrue(OCCTKernel.isEdgeOnAxis(
            points: onAxisPoints,
            axisPoint: axisPoint,
            axisDirection: axisDirection
        ))
        XCTAssertFalse(OCCTKernel.isEdgeOnAxis(
            points: offAxisPoints,
            axisPoint: axisPoint,
            axisDirection: axisDirection
        ))

        let expected = L("This edge lies on the axis and would not move.")
        let edgeResult = RotateAroundAxisBuild.rotateEdge(
            body: box,
            edgePoints: onAxisPoints,
            axisPoint: axisPoint,
            axisDirection: axisDirection,
            angleDegrees: 45
        )
        guard case .failure(let edgeMessage) = edgeResult else {
            return XCTFail("Expected edge-on-axis refusal; got \(edgeResult)")
        }
        XCTAssertEqual(edgeMessage, expected)

        let onAxisItem = makeEdgeItem(body: box, start: SIMD3(0, 0, 20), end: SIMD3(0, 20, 20))
        let bodyResult = RotateAroundAxisBuild.applyToBody(
            body: box,
            faces: [],
            edges: [onAxisItem],
            axisPoint: axisPoint,
            axisDirection: axisDirection,
            angleDegrees: 45
        )
        guard case .failure(let bodyMessage) = bodyResult else {
            return XCTFail("Expected applyToBody refusal for edge on axis; got \(bodyResult)")
        }
        XCTAssertEqual(bodyMessage, expected)
    }

    // MARK: - §7 Crossing (Before Phase 5)

    func testParallelTopEdgeCrossingAt165DegreesIsRefusedAsSelfIntersection() throws {
        let box = try makeBox20()
        let edgePoints: [SIMD3<Double>] = [SIMD3(20, 0, 20), SIMD3(20, 20, 20)]
        let axisPoint = SIMD3<Double>(0, 0, 20)
        let axisDirection = SIMD3<Double>(0, -1, 0)

        let edgeResult = RotateAroundAxisBuild.rotateEdge(
            body: box,
            edgePoints: edgePoints,
            axisPoint: axisPoint,
            axisDirection: axisDirection,
            angleDegrees: 165
        )
        guard case .failure(let message) = edgeResult else {
            return XCTFail("Expected self-intersection refusal at 165°; got \(edgeResult)")
        }
        XCTAssertEqual(message, RotateAroundAxisBuild.selfIntersectionMessage)

        let edgeItem = makeEdgeItem(body: box, start: SIMD3(20, 0, 20), end: SIMD3(20, 20, 20))
        let bodyResult = RotateAroundAxisBuild.applyToBody(
            body: box,
            faces: [],
            edges: [edgeItem],
            axisPoint: axisPoint,
            axisDirection: axisDirection,
            angleDegrees: 165
        )
        guard case .failure(let bodyMessage) = bodyResult else {
            return XCTFail("Expected applyToBody self-intersection refusal at 165°; got \(bodyResult)")
        }
        XCTAssertEqual(bodyMessage, RotateAroundAxisBuild.selfIntersectionMessage)
    }

    func testParallelTopEdgeCrossingAt160DegreesPositiveAndNegativeIsRefusedWithoutMeshFallback() throws {
        let box = try makeBox20()
        let edgePoints: [SIMD3<Double>] = [SIMD3(20, 0, 20), SIMD3(20, 20, 20)]
        let edgeItem = makeEdgeItem(body: box, start: SIMD3(20, 0, 20), end: SIMD3(20, 20, 20))
        let axisPoint = SIMD3<Double>(0, 0, 20)
        let axisDirection = SIMD3<Double>(0, -1, 0)

        for angle in [160.0, -160.0] {
            let edgeResult = RotateAroundAxisBuild.rotateEdge(
                body: box,
                edgePoints: edgePoints,
                axisPoint: axisPoint,
                axisDirection: axisDirection,
                angleDegrees: angle
            )
            guard case .failure(let message) = edgeResult else {
                return XCTFail("Expected self-intersection refusal at \(angle)°; got \(edgeResult)")
            }
            XCTAssertEqual(message, RotateAroundAxisBuild.selfIntersectionMessage, "at \(angle)°")

            let bodyResult = RotateAroundAxisBuild.applyToBody(
                body: box,
                faces: [],
                edges: [edgeItem],
                axisPoint: axisPoint,
                axisDirection: axisDirection,
                angleDegrees: angle
            )
            guard case .failure(let bodyMessage) = bodyResult else {
                return XCTFail("Expected applyToBody self-intersection refusal at \(angle)°; got \(bodyResult)")
            }
            XCTAssertEqual(bodyMessage, RotateAroundAxisBuild.selfIntersectionMessage, "at \(angle)°")
        }
    }

    // MARK: - §7 Mesh Last Resort

    func testHoledWallTwistProducesValidClosedMeshFallbackOrCleanRefusal() throws {
        let box = try makeBox20()
        let boxBrep = try XCTUnwrap(box.brep)
        // Drill a through-hole along X through both side walls (x = 0 and x = 20).
        let holePlacement = Transform3D(
            translation: SIMD3(-10, 10, 10),
            rotation: simd_quatd(angle: .pi / 2, axis: SIMD3(0, 1, 0)),
            scale: 1
        )
        let cutter = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 3, height: 40),
            placement: holePlacement
        ))
        let holedBrep = try OCCTKernel.booleanResult(
            boxBrep,
            cutter,
            op: OCCTKernel.booleanOp(.subtract)
        ).get().handle
        let holedBody = try XCTUnwrap(STEPKit.body(from: holedBrep, name: "HoledBox", revision: 1))
        let topFace = try topFaceItem(of: holedBody)

        let result = RotateAroundAxisBuild.applyToBody(
            body: holedBody,
            faces: [topFace],
            edges: [],
            axisPoint: SIMD3(0, 0, 0),
            axisDirection: SIMD3(0, 0, 1),
            angleDegrees: 30
        )

        switch result {
        case .mesh(let mesh, let warning):
            XCTAssertEqual(warning, BooleanToolText.meshWarning)
            XCTAssertFalse(mesh.polygons.isEmpty)
            let render = EuclidBridge.renderMesh(from: mesh)
            XCTAssertTrue(MeshIntegrity.isClosed(render), "Mesh fallback must never be open")
        case .failure(let message):
            XCTAssertFalse(message.isEmpty)
        case .exact(let handle, _):
            XCTAssertTrue(OCCTKernel.healthReport(for: handle).isValid)
        }
    }

    // MARK: - §7 Several Items (Atomic Failure, Commit & Single Undo)

    @MainActor
    func testMultiBodyAtomicFailureLeavesNothingChangedThenValidCommitSucceedsInOneUndo() throws {
        let vm = try makeViewModel()
        var boxA = try makeBox20(name: "BoxA", offsetX: 0)
        boxA.material = BodyMaterialSpec(baseColor: SIMD4(0.9, 0.2, 0.2, 1))
        var boxB = try makeBox20(name: "BoxB", offsetX: 30)
        boxB.material = BodyMaterialSpec(baseColor: SIMD4(0.2, 0.4, 0.9, 1))

        vm.session.perform(AddBodyCommand(body: boxA))
        vm.session.perform(AddBodyCommand(body: boxB))
        let undoBefore = vm.session.undoStack.undoCommands.count

        let faceA = try topFaceItem(of: boxA)
        let onAxisEdgeB = makeEdgeItem(body: boxB, start: SIMD3(30, 0, 20), end: SIMD3(30, 20, 20))

        // Axis runs along boxB's x = 0 (world x = 30), z = 20 along Y — so onAxisEdgeB lies on it,
        // while faceA tilts cleanly about that axis.
        let axis = RotateAroundAxisState.Axis(
            source: .worldAxis(SIMD3(0, 1, 0)),
            point: SIMD3(30, 0, 20),
            direction: SIMD3(0, 1, 0),
            edge: nil,
            anchor: SIMD3(30, 10, 20)
        )

        vm.rotateAroundAxisState = RotateAroundAxisState(
            items: [
                RotateAroundAxisState.Item(target: .face(faceA), anchor: SIMD3(10, 10, 20)),
                RotateAroundAxisState.Item(target: .edge(onAxisEdgeB), anchor: SIMD3(30, 10, 20)),
            ],
            axis: axis,
            angleDegrees: 25
        )

        let beforeA = try XCTUnwrap(vm.session.document.body(with: boxA.id))
        let beforeB = try XCTUnwrap(vm.session.document.body(with: boxB.id))

        // Commit must fail atomically: neither body mutates and no undo command lands.
        vm.applyRotateAroundAxis()

        XCTAssertNotNil(vm.rotateAroundAxisState)
        XCTAssertNotNil(vm.rotateAroundAxisState?.failureMessage)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore)
        let afterFailA = try XCTUnwrap(vm.session.document.body(with: boxA.id))
        let afterFailB = try XCTUnwrap(vm.session.document.body(with: boxB.id))
        XCTAssertEqual(afterFailA.meshRevision, beforeA.meshRevision)
        XCTAssertEqual(afterFailB.meshRevision, beforeB.meshRevision)
        XCTAssertEqual(afterFailA.render.positions, beforeA.render.positions)
        XCTAssertEqual(afterFailB.render.positions, beforeB.render.positions)

        // Replace boxB's item with its off-axis edge (x = 50, z = 20) and commit.
        let offAxisEdgeB = makeEdgeItem(body: boxB, start: SIMD3(50, 0, 20), end: SIMD3(50, 20, 20))
        vm.rotateAroundAxisState = RotateAroundAxisState(
            items: [
                RotateAroundAxisState.Item(target: .face(faceA), anchor: SIMD3(10, 10, 20)),
                RotateAroundAxisState.Item(target: .edge(offAxisEdgeB), anchor: SIMD3(50, 10, 20)),
            ],
            axis: RotateAroundAxisState.Axis(
                source: .worldAxis(SIMD3(0, -1, 0)),
                point: SIMD3(30, 0, 20),
                direction: SIMD3(0, -1, 0),
                edge: nil,
                anchor: SIMD3(30, 10, 20)
            ),
            angleDegrees: 30
        )

        vm.applyRotateAroundAxis()

        XCTAssertNil(vm.rotateAroundAxisState)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore + 1)
        XCTAssertEqual(vm.session.undoStack.undoCommands.last?.title, L("Rotate Around Axis"))

        let committedA = try XCTUnwrap(vm.session.document.body(with: boxA.id))
        let committedB = try XCTUnwrap(vm.session.document.body(with: boxB.id))
        XCTAssertEqual(committedA.id, boxA.id)
        XCTAssertEqual(committedB.id, boxB.id)
        XCTAssertEqual(committedA.material, boxA.material)
        XCTAssertEqual(committedB.material, boxB.material)
        XCTAssertNotEqual(OCCTKernel.volume(try XCTUnwrap(committedA.brep)), 8000, accuracy: 1.0)
        XCTAssertNotEqual(OCCTKernel.volume(try XCTUnwrap(committedB.brep)), 8000, accuracy: 1.0)

        // Single undo restores both bodies cleanly.
        vm.session.undo()
        let restoredA = try XCTUnwrap(vm.session.document.body(with: boxA.id))
        let restoredB = try XCTUnwrap(vm.session.document.body(with: boxB.id))
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(restoredA.brep)), 8000, accuracy: 0.01)
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(restoredB.brep)), 8000, accuracy: 0.01)
    }

    // MARK: - Redundant Item Filtering & Preview Stale Discard

    func testFilterRedundantItemsDropsEdgesAndFacesOwnedByBodyItem() throws {
        let box1 = try makeBox20(name: "Box1", offsetX: 0)
        let box2 = try makeBox20(name: "Box2", offsetX: 30)
        let f1 = try topFaceItem(of: box1)
        let e1 = makeEdgeItem(body: box1, start: SIMD3(20, 0, 20), end: SIMD3(20, 20, 20))
        let f2 = try topFaceItem(of: box2)
        let e2OnTop = makeEdgeItem(body: box2, start: SIMD3(50, 0, 20), end: SIMD3(50, 20, 20))
        let e2OffTop = makeEdgeItem(body: box2, start: SIMD3(50, 0, 0), end: SIMD3(50, 20, 0))

        let items: [RotateAroundAxisState.Item] = [
            RotateAroundAxisState.Item(target: .body(box1.id), anchor: SIMD3(10, 10, 10)),
            RotateAroundAxisState.Item(target: .face(f1), anchor: SIMD3(10, 10, 20)),
            RotateAroundAxisState.Item(target: .edge(e1), anchor: SIMD3(20, 10, 20)),
            RotateAroundAxisState.Item(target: .face(f2), anchor: SIMD3(40, 10, 20)),
            RotateAroundAxisState.Item(target: .edge(e2OnTop), anchor: SIMD3(50, 10, 20)),
            RotateAroundAxisState.Item(target: .edge(e2OffTop), anchor: SIMD3(50, 10, 0)),
        ]

        let filtered = RotateAroundAxisBuild.filterRedundantItems(items)
        XCTAssertEqual(filtered.bodies, [box1.id])
        XCTAssertNil(filtered.facesByBody[box1.id])
        XCTAssertNil(filtered.edgesByBody[box1.id])
        XCTAssertEqual(filtered.facesByBody[box2.id], [f2])
        XCTAssertEqual(filtered.edgesByBody[box2.id], [e2OnTop, e2OffTop])

        let filteredWithBodies = RotateAroundAxisBuild.filterRedundantItems(
            items,
            in: [box1.id: box1, box2.id: box2]
        )
        XCTAssertEqual(filteredWithBodies.bodies, [box1.id])
        XCTAssertNil(filteredWithBodies.facesByBody[box1.id])
        XCTAssertNil(filteredWithBodies.edgesByBody[box1.id])
        XCTAssertEqual(filteredWithBodies.facesByBody[box2.id], [f2])
        XCTAssertEqual(filteredWithBodies.edgesByBody[box2.id], [e2OffTop])
    }

    func testShouldAdoptPreviewDiscardsStaleGenerationAndClosedTool() {
        XCTAssertTrue(EditorViewModel.shouldAdoptPreview(snapshotGen: 7, currentGen: 7, isOpen: true))
        XCTAssertFalse(EditorViewModel.shouldAdoptPreview(snapshotGen: 6, currentGen: 7, isOpen: true))
        XCTAssertFalse(EditorViewModel.shouldAdoptPreview(snapshotGen: 7, currentGen: 7, isOpen: false))
        XCTAssertFalse(EditorViewModel.shouldAdoptPreview(snapshotGen: 5, currentGen: 7, isOpen: false))
    }
}
