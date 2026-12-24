//
//  MixedPickTests.swift
//  modlr3dTests
//
//  Selecting several edges, faces and bodies together: the count text, the
//  pick value, and the Pencil and mouse taps that build it.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class MixedPickTests: XCTestCase {

    /// See SelectionTests.retainedViewModels: view models leak deliberately.
    private static var retainedViewModels: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Mixed Pick Test")
        context.insert(project)
        let viewModel = EditorViewModel(project: project, modelContext: context)
        Self.retainedViewModels.append(viewModel)
        return viewModel
    }

    /// A 2 × 2 × 2 mesh box: x, z in −1…1 around `x`, y in 0…2.
    @discardableResult
    private func addMeshBox(_ vm: EditorViewModel, _ name: String, x: Double) -> Body {
        var transform = Transform3D.identity
        transform.translation = SIMD3(x, 0, 0)
        var document = vm.session.document
        let body = Body(name: name, transform: transform,
                        euclidMesh: .primitive(.box(width: 2, depth: 2, height: 2)),
                        revision: document.nextRevision())
        vm.session.perform(AddBodyCommand(body: body))
        return body
    }

    /// A 2 × 2 × 2 B-rep box moved so its top centre is at (x, 2, 0).
    @discardableResult
    private func addSolidBox(_ vm: EditorViewModel, _ name: String, x: Double) throws -> Body {
        let shape = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 2, depth: 2, height: 2),
                                                            placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(shape))
        var body = try XCTUnwrap(STEPKit.body(from: shape, name: name, revision: 1))
        body.transform.translation = SIMD3(x - (b.min.x + b.max.x) / 2, -b.min.y, -(b.min.z + b.max.z) / 2)
        vm.session.perform(AddBodyCommand(body: body))
        return body
    }

    private func down(_ x: Float, _ z: Float = 0.3) -> Ray {
        Ray(origin: SIMD3(x, 10, z), direction: SIMD3(0, -1, 0))
    }

    private func pencil(_ vm: EditorViewModel) {
        vm.tapInput = .pencil
        addTeardownBlock { @MainActor in vm.tapInput = .pointer }
    }

    // MARK: - Text

    func testCountTextForEveryCombination() {
        XCTAssertNil(SelectionCountText.text(edges: 0, faces: 0, bodies: 0))
        XCTAssertEqual(SelectionCountText.text(edges: 1, faces: 0, bodies: 0), "1 edge")
        XCTAssertEqual(SelectionCountText.text(edges: 2, faces: 0, bodies: 0), "2 edges")
        XCTAssertEqual(SelectionCountText.text(edges: 0, faces: 1, bodies: 0), "1 face")
        XCTAssertEqual(SelectionCountText.text(edges: 0, faces: 3, bodies: 0), "3 faces")
        XCTAssertEqual(SelectionCountText.text(edges: 0, faces: 0, bodies: 1), "1 body")
        XCTAssertEqual(SelectionCountText.text(edges: 0, faces: 0, bodies: 3), "3 bodies")
        XCTAssertEqual(SelectionCountText.text(edges: 2, faces: 0, bodies: 1), "2 edges, 1 body")
        XCTAssertEqual(SelectionCountText.text(edges: 1, faces: 2, bodies: 0), "1 edge, 2 faces")
        XCTAssertEqual(SelectionCountText.text(edges: 0, faces: 1, bodies: 2), "1 face, 2 bodies")
        XCTAssertEqual(SelectionCountText.text(edges: 2, faces: 3, bodies: 1), "2 edges, 3 faces, 1 body")
    }

    // MARK: - Value

    func testPickTogglesCountsAndPrunes() {
        let a = BodyID(), b = BodyID()
        func edge(_ x: Float) -> SelectableEdge {
            SelectableEdge(start: SIMD3(x, 0, 0), end: SIMD3(x, 1, 0),
                           normalA: SIMD3(1, 0, 0), normalB: SIMD3(0, 0, 1), isConvex: true)
        }
        var pick = MixedPick()
        XCTAssertTrue(pick.isEmpty)
        pick.toggle(MixedPick.EdgeItem(bodyID: a, meshRevision: 1, edges: [edge(0)]))
        pick.toggle(MixedPick.EdgeItem(bodyID: a, meshRevision: 1, edges: [edge(2)]))
        pick.toggle(MixedPick.FaceItem(bodyID: b, meshRevision: 4, triangles: [3, 4]))
        XCTAssertEqual(pick.edgeCount, 2)
        XCTAssertEqual(pick.faceCount, 1)
        XCTAssertEqual(pick.bodyIDs, [a, b])
        // Picked again, it leaves.
        pick.toggle(MixedPick.EdgeItem(bodyID: a, meshRevision: 1, edges: [edge(0)]))
        pick.toggle(MixedPick.FaceItem(bodyID: b, meshRevision: 4, triangles: [4, 3]))
        XCTAssertEqual(pick.edgeCount, 1)
        XCTAssertEqual(pick.faceCount, 0)
        // The same edge on another body is another edge.
        pick.toggle(MixedPick.EdgeItem(bodyID: b, meshRevision: 4, edges: [edge(2)]))
        XCTAssertEqual(pick.edgeCount, 2)
        // A changed body's items go; a gone body's too.
        let pruned = pick.pruned(revisions: [a: 2, b: 4])
        XCTAssertEqual(pruned.edges.map(\.bodyID), [b])
        XCTAssertTrue(pick.pruned(revisions: [:]).isEmpty)
    }

    // MARK: - Selection order

    func testSelectionOrderFollowsThePicks() throws {
        let vm = try makeViewModel()
        let a = addMeshBox(vm, "A", x: 0)
        let b = addMeshBox(vm, "B", x: 10)
        let c = addMeshBox(vm, "C", x: 20)
        vm.selection = [c.id]
        vm.selection.insert(a.id)
        vm.selection.insert(b.id)
        XCTAssertEqual(vm.selectionOrder, [c.id, a.id, b.id])
        vm.selection.remove(a.id)
        XCTAssertEqual(vm.selectionOrder, [c.id, b.id])
        // What comes in together comes in document order.
        vm.selection = [a.id, b.id, c.id]
        XCTAssertEqual(vm.selectionOrder, [c.id, b.id, a.id])
        vm.selection = []
        XCTAssertEqual(vm.selectionOrder, [])
    }

    // MARK: - Bodies

    func testPencilTapsAddAndRemoveBodies() throws {
        let vm = try makeViewModel()
        let a = addMeshBox(vm, "A", x: 0)
        let b = addMeshBox(vm, "B", x: 10)
        let c = addMeshBox(vm, "C", x: 20)
        vm.selection = [a.id]
        vm.updateModeForSelection()
        pencil(vm)
        vm.handle(.tap(ray: down(10)))
        vm.handle(.tap(ray: down(20)))
        XCTAssertEqual(vm.selection, [a.id, b.id, c.id])
        XCTAssertEqual(vm.selectionCountText, "3 bodies")
        vm.handle(.tap(ray: down(10)))
        XCTAssertEqual(vm.selection, [a.id, c.id])
        XCTAssertEqual(vm.mode, .selected(c.id), "\(vm.mode)")
        vm.handle(.tap(ray: down(20)))
        XCTAssertEqual(vm.selection, [a.id])
        // The only one: the tap drills in to its face.
        vm.handle(.tap(ray: down(0)))
        XCTAssertEqual(vm.mode, .faceSelected(a.id), "\(vm.mode)")
    }

    func testClickAddsMouseTapsToggleBodies() throws {
        let saved = AppSettings.shared.selectionExtension
        defer { AppSettings.shared.selectionExtension = saved }
        AppSettings.shared.selectionExtension = .click
        let vm = try makeViewModel()
        let a = addMeshBox(vm, "A", x: 0)
        let b = addMeshBox(vm, "B", x: 10)
        vm.handle(.tap(ray: down(0)))
        vm.handle(.tap(ray: down(10)))
        XCTAssertEqual(vm.selection, [a.id, b.id])
        XCTAssertEqual(vm.selectionCountText, "2 bodies")
        vm.handle(.tap(ray: down(0)))
        vm.handle(.tap(ray: down(10)))
        XCTAssertTrue(vm.selection.isEmpty)
        XCTAssertNil(vm.selectionCountText)
    }

    // MARK: - Items rows

    func testItemsRowsAddAndRemoveBodies() throws {
        let vm = try makeViewModel()
        let a = addMeshBox(vm, "A", x: 0)
        let b = addMeshBox(vm, "B", x: 10)
        vm.selectItemBody(a.id)
        vm.selectItemBody(b.id)
        XCTAssertEqual(vm.selection, [a.id, b.id])
        XCTAssertEqual(vm.selectionCountText, "2 bodies")
        vm.selectItemBody(a.id)
        XCTAssertEqual(vm.selection, [b.id])
        XCTAssertEqual(vm.mode, .selected(b.id), "\(vm.mode)")
        vm.selectItemBody(b.id)
        XCTAssertEqual(vm.selection, [b.id], "the only pick stays")
    }

    func testItemsRowsPickForAnArmedBoolean() throws {
        let vm = try makeViewModel()
        let a = addMeshBox(vm, "A", x: 0)
        let b = addMeshBox(vm, "B", x: 1)
        let c = addMeshBox(vm, "C", x: 2)
        vm.selection = [a.id]
        vm.armBoolean(.subtract)
        vm.selectItemBody(b.id)
        vm.selectItemBody(c.id)
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.subtract), "the tool stays armed")
        XCTAssertEqual(vm.booleanTool?.primary, [a.id])
        XCTAssertEqual(vm.booleanTool?.secondary, [b.id, c.id])
        XCTAssertEqual(vm.selection, [a.id, b.id, c.id])

        vm.selectItemBody(c.id)
        XCTAssertEqual(vm.booleanTool?.secondary, [b.id])
        vm.setItemHidden(.body(c.id), hidden: true)
        vm.selectItemBody(c.id)
        XCTAssertEqual(vm.booleanTool?.secondary, [b.id], "a hidden body is not picked")
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.subtract))
        vm.cancelBooleanPicking()
    }

    func testAnItemsRowKeepsTheFaceOfAnArmedOffset() throws {
        try XCTSkipUnless(OCCTKernel.useOCCTAsSourceOfTruth, "offset face is B-rep only")
        let vm = try makeViewModel()
        let a = try addSolidBox(vm, "A", x: 0)
        let b = try addSolidBox(vm, "B", x: 10)
        pencil(vm)
        vm.handle(.tap(ray: down(0)))
        XCTAssertEqual(vm.mode, .faceSelected(a.id), "\(vm.mode)")
        vm.selectItemBody(b.id)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(vm.selectionCountText, "1 face, 1 body")
        vm.selectItemBody(b.id)
        XCTAssertEqual(vm.mode, .faceSelected(a.id), "back to the face alone: \(vm.mode)")
    }

    // MARK: - Faces and edges

    func testFacesOnTwoBodiesArePassiveAndBackToOneArmsOffsetFace() throws {
        try XCTSkipUnless(OCCTKernel.useOCCTAsSourceOfTruth, "offset face is B-rep only")
        let vm = try makeViewModel()
        let a = try addSolidBox(vm, "A", x: 0)
        try addSolidBox(vm, "B", x: 10)
        pencil(vm)
        vm.handle(.tap(ray: down(0)))
        XCTAssertEqual(vm.mode, .faceSelected(a.id), "\(vm.mode)")
        XCTAssertEqual(vm.toolContext?.isOffsetFace, true)
        vm.handle(.tap(ray: down(10)))
        XCTAssertEqual(vm.mode, .idle, "\(vm.mode)")
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(vm.pickedFaces.count, 2)
        XCTAssertEqual(vm.selectionCountText, "2 faces")
        // The highlight covers both.
        XCTAssertTrue(vm.scene.profileFills.contains { $0.triangles.count >= 12 })
        vm.handle(.tap(ray: down(10)))
        XCTAssertEqual(vm.mode, .faceSelected(a.id), "\(vm.mode)")
        XCTAssertEqual(vm.toolContext?.offsetTargets.count, 1)
        XCTAssertTrue(vm.pickedFaces.isEmpty)
    }

    func testEdgeAndBodyByDoubleTapThenEmptyTapClears() throws {
        let vm = try makeViewModel()
        let a = addMeshBox(vm, "A", x: 0)
        let b = addMeshBox(vm, "B", x: 10)
        pencil(vm)
        vm.handle(.tap(ray: down(0.97)))
        XCTAssertEqual(vm.mode, .pickingBlendEdges(.fillet), "\(vm.mode)")
        XCTAssertEqual(vm.blendBodyID, a.id)
        // A double-tap on B: its first tap picks B's face, the double-tap
        // makes that the whole body.
        vm.handle(.tap(ray: down(10)))
        XCTAssertEqual(vm.selectionCountText, "1 edge, 1 face")
        vm.handle(.doubleTap(ray: down(10)))
        XCTAssertEqual(vm.selection, [b.id])
        XCTAssertEqual(vm.pickedEdges.count, 1)
        XCTAssertTrue(vm.pickedFaces.isEmpty)
        XCTAssertEqual(vm.selectionCountText, "1 edge, 1 body")
        XCTAssertEqual(vm.mode, .selected(b.id), "\(vm.mode)")

        vm.handle(.tap(ray: down(5, 30)))
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.selection.isEmpty)
        XCTAssertTrue(vm.mixedPick.isEmpty)
        XCTAssertNil(vm.selectionCountText)
    }

    func testCancelSelectionAndHistoryChangeClearThePick() throws {
        let vm = try makeViewModel()
        let b = addMeshBox(vm, "A", x: 0)
        addMeshBox(vm, "B", x: 10)
        pencil(vm)
        vm.handle(.tap(ray: down(0.97)))
        vm.handle(.tap(ray: down(10)))
        XCTAssertFalse(vm.mixedPick.isEmpty)
        vm.cancelToolSelection()
        XCTAssertTrue(vm.mixedPick.isEmpty)

        vm.handle(.tap(ray: down(0.97)))
        vm.handle(.tap(ray: down(10)))
        XCTAssertFalse(vm.mixedPick.isEmpty)
        vm.sanitizeAfterHistoryChange()
        XCTAssertTrue(vm.mixedPick.isEmpty, "undo clears the pick")
        _ = b
    }

    func testChamferFilletStartsWithPickedEdgesOfOneBody() throws {
        let vm = try makeViewModel()
        let a = addMeshBox(vm, "A", x: 0)
        let b = addMeshBox(vm, "B", x: 10)
        pencil(vm)
        vm.handle(.tap(ray: down(0.97)))
        vm.handle(.tap(ray: down(10)))
        vm.handle(.doubleTap(ray: down(10)))
        XCTAssertEqual(vm.selection, [b.id])
        vm.beginBlend(.chamfer)
        XCTAssertEqual(vm.blendBodyID, a.id)
        XCTAssertEqual(vm.blendSelectedEdges.count, 1)
        XCTAssertTrue(vm.mixedPick.isEmpty)
    }

    func testAPendingFacePullIsNotConverted() throws {
        let vm = try makeViewModel()
        let a = addMeshBox(vm, "A", x: 0)
        let b = addMeshBox(vm, "B", x: 10)
        pencil(vm)
        vm.handle(.tap(ray: down(0)))
        XCTAssertEqual(vm.mode, .faceSelected(a.id), "\(vm.mode)")
        vm.setExtrudeDistance(1)
        XCTAssertEqual(vm.toolContext?.distance ?? 0, 1, accuracy: 1e-9)
        vm.handle(.tap(ray: down(10)))
        XCTAssertTrue(vm.mixedPick.isEmpty)
        XCTAssertNotEqual(vm.mode, .idle)
        if case .faceSelected(let id) = vm.mode { XCTAssertEqual(id, b.id) }
    }
}
