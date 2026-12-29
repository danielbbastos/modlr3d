import XCTest
import SwiftData
import Euclid
@testable import modlr3d

/// G8 reference rows, first slice: "Edit Faces" on a shell (and delete-face)
/// row re-enters the face pick seeded with the faces the node has, resolved
/// against the body the feature CONSUMED, and commits by rewriting the node
/// in place — the additive edit mode blends already had as "Edit Edges".
@MainActor
final class HistoryFaceEditTests: XCTestCase {
    nonisolated(unsafe) static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        EditorViewModel.ShellPreviewDebug.reset()
        EditorViewModel.BooleanRunDebug.reset()
        #endif
        super.tearDown()
    }

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "History Face Edit Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// A 10 mm box the feature graph OWNS (a primitive node with the body as
    /// its output — the resize path's arrangement), so a shell on it records
    /// a node and `inputBody` can replay the box back.
    private func ownedBox(_ vm: EditorViewModel) -> BodyID {
        var document = vm.session.document
        let body = Body(name: "Box", transform: .identity,
                        euclidMesh: .primitive(.box(width: 10, depth: 10, height: 10)),
                        revision: document.nextRevision())
        let node = FeatureNode(name: "Box",
                               kind: .primitive(spec: .box(width: 10, depth: 10, height: 10), placement: .identity),
                               outputBodyIDs: [body.id])
        vm.session.perform(CompositeCommand(title: "Box", commands: [
            AddBodyCommand(body: body), AppendFeatureCommand(node: node),
        ]))
        return body.id
    }

    private func volume(_ body: Body) -> Double {
        let p = body.render.positions, idx = body.render.indices
        var six = 0.0
        var i = 0
        while i + 2 < idx.count {
            let a = SIMD3<Double>(p[Int(idx[i])]), b = SIMD3<Double>(p[Int(idx[i + 1])]), c = SIMD3<Double>(p[Int(idx[i + 2])])
            six += simd_dot(a, simd_cross(b, c))
            i += 3
        }
        return abs(six) / 6
    }

    private func tap(_ vm: EditorViewModel, from origin: SIMD3<Float>, toward direction: SIMD3<Float>) {
        vm.handle(.tap(ray: Ray(origin: origin, direction: simd_normalize(direction))))
    }

    func testEditFacesReopensAShellSeededAndCommitsInPlace() async throws {
        let vm = try makeViewModel()
        let boxID = ownedBox(vm)
        await vm.session.rebuildsSettled()

        // Shell the box with its top open, the way the tool does it.
        vm.toggleSelection(of: boxID)
        await vm.session.rebuildsSettled()
        vm.beginShell()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.mode, .pickingShellFaces)
        tap(vm, from: SIMD3(0, 20, 0), toward: SIMD3(0, -1, 0)) // top face (y = 10)
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
        vm.commitShell()
        await vm.session.rebuildsSettled()
        let shellNode = try XCTUnwrap(vm.session.document.features.nodes.last)
        guard case let .shell(_, faces1, thickness, _) = shellNode.kind else { return XCTFail("shell node recorded") }
        XCTAssertEqual(faces1.count, 1)
        XCTAssertEqual(thickness.value, 2, accuracy: 1e-9)
        XCTAssertEqual(vm.session.document.features.nodes.count, 2)
        XCTAssertEqual(vm.referenceEditLabel(shellNode.id), "Edit Faces")
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: boxID))), 1000 - 6 * 6 * 8, accuracy: 1)

        // Edit Faces: the pick reopens on the CONSUMED box, seeded.
        XCTAssertTrue(vm.beginReferenceEdit(shellNode.id))
        XCTAssertEqual(vm.mode, .pickingShellFaces)
        XCTAssertEqual(vm.shellEditingFeature, shellNode.id)
        XCTAssertEqual(vm.shellSelectedFaces.count, 1, "seeded with the open face it has")
        XCTAssertEqual(vm.shellThickness, 2, accuracy: 1e-9)
        await waitUntilAsync("previewing the input re-shelled") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        XCTAssertNotNil(vm.shellPreview, "previewing the input re-shelled")

        // Add the +x side; the document's copy is hollow, the pick is not fooled.
        tap(vm, from: SIMD3(20, 5, 0), toward: SIMD3(-1, 0, 0))
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.shellSelectedFaces.count, 2)
        vm.commitShell()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.session.document.features.nodes.count, 2, "edited in place — no second shell")
        guard case let .shell(_, faces2, _, _)? = vm.session.document.features.node(shellNode.id)?.kind else {
            return XCTFail("shell node kept")
        }
        XCTAssertEqual(faces2.count, 2)
        XCTAssertEqual(vm.mode, .idle, "a finished modification leaves nothing selected")
        XCTAssertNil(vm.shellEditingFeature)
        // Two open faces: the cavity runs 8 (x, open side) × 8 (y, open top) × 6.
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: boxID))), 1000 - 8 * 8 * 6, accuracy: 1)

        // One undo step back to the single-face shell.
        vm.session.undo()
        await vm.session.rebuildsSettled()
        guard case let .shell(_, faces3, _, _)? = vm.session.document.features.node(shellNode.id)?.kind else {
            return XCTFail("shell node kept")
        }
        XCTAssertEqual(faces3.count, 1)
    }

    func testAVariableDrivenThicknessStaysDrivenWhenUntouched() async throws {
        let vm = try makeViewModel()
        let boxID = ownedBox(vm)
        await vm.session.rebuildsSettled()
        vm.toggleSelection(of: boxID)
        vm.beginShell()
        tap(vm, from: SIMD3(0, 20, 0), toward: SIMD3(0, -1, 0))
        vm.commitShell()
        await vm.session.rebuildsSettled()
        let id = try XCTUnwrap(vm.session.document.features.nodes.last).id
        func wall() -> Expr? {
            guard case let .shell(_, _, wall, _)? = vm.session.document.features.node(id)?.kind else { return nil }
            return wall
        }
        let wallName = try XCTUnwrap(vm.createVariable(holding: "3", preferredName: "size"))
        vm.editFeatureExpr(id, text: wallName)
        await vm.session.rebuildsSettled()
        XCTAssertEqual(wall(), Expr(value: 3, formula: wallName))
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.shellEditingFeature, id)
        XCTAssertEqual(vm.shellThickness, 3)
        tap(vm, from: SIMD3(20, 5, 0), toward: SIMD3(-1, 0, 0)) // open the +x side too
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.shellSelectedFaces.count, 2, "its row tapped again keeps what is not applied yet")
        vm.commitShell()
        await vm.session.rebuildsSettled()
        guard case let .shell(_, faces, _, _)? = vm.session.document.features.node(id)?.kind else { return XCTFail() }
        XCTAssertEqual(faces.count, 2)
        XCTAssertEqual(wall(), Expr(value: 3, formula: wallName), "only the faces changed")

        let variable = try XCTUnwrap(vm.session.document.variables.first)
        vm.setVariable(variable.id, name: variable.name, expression: "2")
        await vm.session.rebuildsSettled()
        XCTAssertEqual(wall(), Expr(value: 2, formula: wallName), "follows its variable")

        // Changed while the step is open: the tool holds the old value, so it
        // closes and cannot write it back.
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.shellThickness, 2)
        vm.setVariable(variable.id, name: variable.name, expression: "3")
        XCTAssertNil(vm.shellEditingFeature)
        XCTAssertEqual(vm.mode, .idle)
        vm.commitShell()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(wall(), Expr(value: 3, formula: wallName))

        vm.selectHistoryRow(id)
        vm.shellThickness = 1
        vm.commitShell()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(wall(), Expr(value: 1), "a new thickness is a plain number")
    }

    func testAnOpenDeleteFaceStepKeepsItsPickAndClosesOnAHistoryChange() async throws {
        let vm = try makeViewModel()
        let boxID = ownedBox(vm)
        let name = try XCTUnwrap(vm.createVariable(holding: "3", preferredName: "size"))
        let box = try XCTUnwrap(vm.session.document.features.nodes.first)
        let node = FeatureNode(name: "Delete", kind: .deleteFace(
            body: BodyRef(producer: box.id, bodyID: boxID), faces: []), outputBodyIDs: [boxID])
        vm.session.perform(AppendFeatureCommand(node: node))
        await vm.session.rebuildsSettled()
        vm.selectHistoryRow(node.id)
        XCTAssertEqual(vm.deleteFaceEditingFeature, node.id)
        let render = try XCTUnwrap(vm.deleteFaceEditSource).render
        vm.deleteFaceTargets = [try XCTUnwrap(DeleteFaceKit.target(in: render, seedTriangle: 0))]
        vm.selectHistoryRow(node.id)
        XCTAssertEqual(vm.deleteFaceTargets.count, 1, "its row tapped again keeps the pick")
        let variable = try XCTUnwrap(vm.session.document.variables.first)
        vm.setVariable(variable.id, name: name, expression: "2")
        XCTAssertNil(vm.deleteFaceEditingFeature)
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.selection.isEmpty)
        await vm.session.rebuildsSettled()
    }

    func testCancelLeavesTheNodeAloneAndTapsElsewhereAreIgnoredWhileEditing() throws {
        let vm = try makeViewModel()
        let boxID = ownedBox(vm)
        vm.toggleSelection(of: boxID)
        vm.beginShell()
        tap(vm, from: SIMD3(0, 20, 0), toward: SIMD3(0, -1, 0))
        vm.commitShell()
        let shellNode = try XCTUnwrap(vm.session.document.features.nodes.last)

        XCTAssertTrue(vm.beginReferenceEdit(shellNode.id))
        // A tap that hits nothing (or another body) does not re-target the edit.
        tap(vm, from: SIMD3(100, 100, 100), toward: SIMD3(0, -1, 0))
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
        vm.cancelShell()
        XCTAssertNil(vm.shellEditingFeature)
        guard case let .shell(_, faces, _, _)? = vm.session.document.features.node(shellNode.id)?.kind else {
            return XCTFail("shell node kept")
        }
        XCTAssertEqual(faces.count, 1)
        XCTAssertEqual(vm.session.document.features.nodes.count, 2)
    }

    func testReferenceLabelsPerKindAndAnUnreplayableInputRefuses() throws {
        let vm = try makeViewModel()
        let body = BodyRef(producer: FeatureID(), bodyID: BodyID())
        let fillet = FeatureNode(name: "F", kind: .fillet(body: body, edges: [], radius: Expr(value: 1)), outputBodyIDs: [])
        let delete = FeatureNode(name: "D", kind: .deleteFace(body: body, faces: []), outputBodyIDs: [])
        let mirror = FeatureNode(name: "M", kind: .mirror(body: body, plane: PlaneRef(source: .ground), keepOriginal: true), outputBodyIDs: [])
        let box = FeatureNode(name: "Box", kind: .primitive(spec: .box(width: 1, depth: 1, height: 1), placement: .identity), outputBodyIDs: [])
        for node in [fillet, delete, mirror, box] { vm.session.perform(AppendFeatureCommand(node: node)) }
        XCTAssertEqual(vm.referenceEditLabel(fillet.id), "Edit Edges")
        XCTAssertEqual(vm.referenceEditLabel(delete.id), "Edit Faces")
        XCTAssertEqual(vm.referenceEditLabel(mirror.id), "Edit Body")
        XCTAssertNil(vm.referenceEditLabel(box.id), "a primitive has no reference to re-pick")
        // Dangling body refs: the input cannot be replayed, so the edit refuses
        // with a message instead of arming a pick on nothing.
        XCTAssertFalse(vm.beginReferenceEdit(delete.id))
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertFalse(vm.beginReferenceEdit(box.id))
    }

    /// Release no longer waits for the kernel: spin the run loop until the
    /// value let go at has landed.
    private func settle(_ vm: EditorViewModel) {
        waitUntil("release settled") { !vm.isSettlingFaceDrag }
    }

    /// Spin the main run loop until `done` holds.
    private func waitUntil(_ what: String, timeout: TimeInterval = 20,
                           _ done: @escaping () -> Bool) {
        let landed = expectation(description: what)
        func poll() {
            if done() { landed.fulfill() } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }
        poll()
        wait(for: [landed], timeout: timeout)
    }

    /// `waitUntil` for async tests: `wait(for:)` would block the main actor.
    private func waitUntilAsync(_ what: String, timeout: TimeInterval = 20,
                                _ done: @escaping () -> Bool) async {
        let landed = expectation(description: what)
        func poll() {
            if done() { landed.fulfill() } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }
        poll()
        await fulfillment(of: [landed], timeout: timeout)
    }

    func testOffsetFaceBackgroundDragSettlesToExactOCCTOnRelease() throws {
        try XCTSkipUnless(OCCTKernel.useOCCTAsSourceOfTruth, "offset face is B-rep only")
        let vm = try makeViewModel()
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let block: BRepHandle
        let pickPoint: SIMD3<Double>
        let pickRay: Ray
        if let data = try? Data(contentsOf: url),
           let raw = OCCTBridge.rawShape(fromSerialized: data) {
            block = BRepHandle(raw)
            pickPoint = SIMD3<Double>(2.15, 0.4, 4.1)
            pickRay = Ray(origin: SIMD3(2.15, 0.4, 10), direction: SIMD3(0, 0, -1))
        } else {
            // Programmatic equivalent for physical iOS devices where #filePath fixtures are absent:
            // [0, 4.3] × [0, 2.2] × [0, 4.1] box with an R0.8 fillet along the bottom-front edge.
            let box = try XCTUnwrap(OCCTKernel.primitiveShape(
                .box(width: 4.3, depth: 4.1, height: 2.2),
                placement: Transform3D(translation: SIMD3(2.15, 0, 2.05))))
            block = try OCCTKernel.filletResult(
                box, at: [SIMD3(2.15, 0.0, 4.1)], radius: 0.8,
                tolerance: OCCTKernel.matchTolerance(for: box)).get()
            pickPoint = SIMD3<Double>(2.15, 1.5, 4.1)
            pickRay = Ray(origin: SIMD3(2.15, 1.5, 10), direction: SIMD3(0, 0, -1))
        }
        let dragRay = Ray(origin: SIMD3(10, Float(pickPoint.y), 4.1), direction: SIMD3(-1, 0, 0))
        var sourceBody = Body(id: BodyID(), name: "part", transform: .identity, primitive: nil,
                              euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(sourceBody.adoptBRep(block))
        vm.session.perform(AddBodyCommand(body: sourceBody))

        vm.handle(.tap(ray: pickRay))
        XCTAssertEqual(vm.toolContext?.isOffsetFace, true)

        XCTAssertTrue(vm.beginToolDrag(ray: dragRay))
        vm.setExtrudeDistance(-0.2)
        vm.endToolDrag()
        settle(vm)

        let settled = try XCTUnwrap(vm.toolContext?.preview)
        let settledBrep = try XCTUnwrap(settled.brep, "release must settle to exact OCCT B-rep")
        XCTAssertEqual(vm.toolContext?.isPendingValid, true)

        let expected = try OCCTKernel.offsetFacesResult(
            block, at: [pickPoint], distance: -0.2,
            tolerance: OCCTKernel.matchTolerance(for: block), includeTangent: true).get()
        XCTAssertEqual(OCCTKernel.volume(settledBrep), OCCTKernel.volume(expected), accuracy: 1e-4)

        // Dragging past OCCT's limit from a prior exact preview holds the prior exact B-rep
        // and snaps back to the last valid distance on release.
        XCTAssertTrue(vm.beginToolDrag(ray: dragRay))
        vm.setExtrudeDistance(-50)
        vm.endToolDrag()
        settle(vm)
        XCTAssertNotNil(vm.toolContext?.preview?.brep, "release past limit after prior exact preview preserves exact B-rep")
        XCTAssertEqual(vm.toolContext?.isPendingValid, true)
        XCTAssertEqual(vm.toolContext?.distance ?? 0, -0.2, accuracy: 1e-6)

        // Dragging past OCCT's limit from zero (no prior exact preview) must leave no preview and report refusal.
        vm.cancelTool()
        vm.handle(.tap(ray: pickRay))
        XCTAssertEqual(vm.toolContext?.isOffsetFace, true)
        XCTAssertTrue(vm.beginToolDrag(ray: dragRay))
        vm.setExtrudeDistance(-50)
        vm.endToolDrag()
        settle(vm)
        XCTAssertNil(vm.toolContext?.preview, "release past limit with no prior exact preview clears preview")
        XCTAssertEqual(vm.toolContext?.isPendingValid, false)
        XCTAssertNotNil(vm.offsetFaceRefusal)

        // Zero-distance drag from a settled exact preview must clear the preview on release.
        vm.cancelTool()
        vm.handle(.tap(ray: pickRay))
        XCTAssertEqual(vm.toolContext?.isOffsetFace, true)
        XCTAssertTrue(vm.beginToolDrag(ray: dragRay))
        vm.setExtrudeDistance(-0.2)
        vm.endToolDrag()
        settle(vm)
        XCTAssertNotNil(vm.toolContext?.preview?.brep)

        XCTAssertTrue(vm.beginToolDrag(ray: dragRay))
        vm.setExtrudeDistance(0)
        XCTAssertNil(vm.toolContext?.preview)
        vm.endToolDrag()
        settle(vm)
        XCTAssertNil(vm.toolContext?.preview, "zero-distance drag must not restore the prior exact preview")
        XCTAssertEqual(vm.toolContext?.isPendingValid, true)
    }

    // MARK: Analytic Shell background previews, reuse, and detached commit

    #if DEBUG
    private func analyticBox(_ vm: EditorViewModel) throws -> Body {
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let body = try XCTUnwrap(STEPKit.body(from: brep, name: "Box", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        return body
    }

    func testAnalyticShellPreviewRunsOffMainAndCopiesSourceOnce() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        vm.toggleSelection(of: box.id)
        EditorViewModel.ShellPreviewDebug.reset()
        vm.beginShell()
        waitUntil("initial shell preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.main, 0)
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.previewCopies, 1)

        vm.shellThickness = 1.5
        waitUntil("1.5 mm shell preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.main, 0)
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.previewCopies, 1)
    }

    func testAnalyticShellCommitReusesPreviewWithoutSecondKernelBuild() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        let before = OCCTKernel.volume(try XCTUnwrap(box.brep))
        vm.toggleSelection(of: box.id)
        vm.beginShell()
        waitUntil("shell preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        let shown = try XCTUnwrap(vm.shellPreview?.brep)
        EditorViewModel.ShellPreviewDebug.reset()
        vm.commitShell()
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 0, "no second kernel shell")
        let committed = try XCTUnwrap(vm.session.document.body(with: box.id))
        XCTAssertTrue(committed.brep === shown, "the preview's own B-rep is kept")
        XCTAssertLessThan(OCCTKernel.volume(try XCTUnwrap(committed.brep)), before)
        XCTAssertEqual(vm.mode, .idle)
    }

    func testAnalyticShellCommitWhilePreviewInFlightWaitsAndCanBeCancelled() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        let before = OCCTKernel.volume(try XCTUnwrap(box.brep))
        vm.toggleSelection(of: box.id)
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0.25
        vm.beginShell()
        vm.commitShell()
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0
        XCTAssertTrue(vm.isComputingShellCommit, "card shows while waiting")
        vm.cancelShellCommit()
        XCTAssertFalse(vm.isComputingShellCommit)
        XCTAssertEqual(vm.mode, .pickingShellFaces, "Cancel keeps shell armed")
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: box.id)?.brep)),
                       before, accuracy: 1e-9)
        waitUntil("preview settles") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        vm.commitShell()
        waitUntil("committed") { vm.mode == .idle }
        XCTAssertFalse(vm.isComputingShellCommit)
        XCTAssertLessThan(OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: box.id)?.brep)), before)
    }

    func testAnalyticShellCancelAfterCancellingSlowCommitNeverWaits() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        let before = OCCTKernel.volume(try XCTUnwrap(box.brep))
        vm.toggleSelection(of: box.id)
        vm.beginShell()
        waitUntil("initial preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        vm.shellPreview = nil
        EditorViewModel.ShellPreviewDebug.reset()
        EditorViewModel.ShellPreviewDebug.commitBuildDelay = 2
        vm.commitShell()
        XCTAssertTrue(vm.isComputingShellCommit)
        waitUntil("detached commit copied source") { EditorViewModel.ShellPreviewDebug.counts.all >= 1 }
        vm.cancelShellCommit()
        let started = Date()
        vm.cancelShell()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertNotEqual(vm.mode, .pickingShellFaces)
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: box.id)?.brep)),
                       before, accuracy: 1e-9)
    }

    func testFailedMeshShellCommitKeepsTheBodySelected() throws {
        let vm = try makeViewModel()
        // A mesh-only body (no B-rep): the commit builds the shell itself.
        var document = vm.session.document
        let body = Body(name: "Box", transform: .identity,
                        euclidMesh: .primitive(.box(width: 10, depth: 10, height: 10)),
                        revision: document.nextRevision())
        vm.session.perform(AddBodyCommand(body: body))
        XCTAssertNil(body.brep)
        vm.toggleSelection(of: body.id)
        vm.beginShell()
        XCTAssertEqual(vm.mode, .pickingShellFaces)
        vm.shellThickness = 50
        waitUntil("preview settles") { !vm.isSettlingShellPreview }
        try XCTSkipIf(vm.shellPreview != nil, "a 50 mm wall built on a 10 mm box")
        vm.commitShell()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertEqual(vm.mode, .selected(body.id))
        XCTAssertEqual(vm.selection, [body.id])
        XCTAssertNil(vm.shellBodyID)
    }

    func testAnalyticShellKnownRefusalReportsAtOnceWithoutKernel() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        let before = OCCTKernel.volume(try XCTUnwrap(box.brep))
        vm.toggleSelection(of: box.id)
        vm.beginShell()
        waitUntil("initial preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        tap(vm, from: SIMD3(0, 20, 0), toward: SIMD3(0, -1, 0))
        waitUntil("opened preview lands") { !vm.isSettlingShellPreview }
        vm.shellThickness = 50
        waitUntil("refusal lands") { !vm.isSettlingShellPreview }
        XCTAssertNil(vm.shellPreview)
        EditorViewModel.ShellPreviewDebug.reset()
        vm.commitShell()
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 0, "no kernel run")
        XCTAssertFalse(vm.isComputingShellCommit)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertEqual(vm.mode, .pickingShellFaces)
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: box.id)?.brep)),
                       before, accuracy: 1e-9)
    }

    func testShellThicknessEditsAreIgnoredDuringInFlightCommit() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        let before = OCCTKernel.volume(try XCTUnwrap(box.brep))
        vm.toggleSelection(of: box.id)
        vm.beginShell()
        waitUntil("initial preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        let originalThickness = vm.shellThickness
        vm.shellPreview = nil
        EditorViewModel.ShellPreviewDebug.reset()
        EditorViewModel.ShellPreviewDebug.commitBuildDelay = 0.25
        defer { EditorViewModel.ShellPreviewDebug.reset() }

        vm.commitShell()
        XCTAssertTrue(vm.isComputingShellCommit)

        vm.shellThickness = 5.0
        XCTAssertEqual(vm.shellThickness, originalThickness, accuracy: 1e-9)

        waitUntil("committed") { !vm.isComputingShellCommit && vm.mode == .idle }
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 1)
        XCTAssertLessThan(OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: box.id)?.brep)), before)
    }

    // MARK: Shell arrow, signed thickness, corners

    private func openTopShell(_ vm: EditorViewModel, _ box: Body) {
        vm.toggleSelection(of: box.id)
        vm.beginShell()
        waitUntil("initial preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        tap(vm, from: SIMD3(0, 20, 0), toward: SIMD3(0, -1, 0))
        waitUntil("opened preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
    }

    func testShellStartsSharpAtTheDefaultAndZeroCannotCommit() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        vm.toggleSelection(of: box.id)
        vm.beginShell()
        XCTAssertEqual(vm.shellThickness, 2, accuracy: 1e-9)
        XCTAssertEqual(vm.shellCorner, .sharp)
        waitUntil("preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        let closedArrow = try XCTUnwrap(vm.pullArrowState, "closed shell shows top-center arrow")
        let closedBase = try XCTUnwrap(closedArrow.base)
        XCTAssertEqual(simd_distance(closedBase, SIMD3(0, 10, 0)), 0, accuracy: 1e-4)
        XCTAssertEqual(simd_dot(closedArrow.direction, SIMD3(0, -1, 0)), 1, accuracy: 1e-5)
        vm.shellThickness = 0
        XCTAssertNil(vm.shellPreview, "zero: the original body shows")
        XCTAssertFalse(vm.canCommitShell)
        vm.commitShell()
        XCTAssertEqual(vm.mode, .pickingShellFaces, "nothing to commit at zero")
    }

    func testShellArrowDragsInAndOutAcrossZero() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        let before = OCCTKernel.volume(try XCTUnwrap(box.brep))
        openTopShell(vm, box)
        let arrow = try XCTUnwrap(vm.pullArrowState)
        XCTAssertEqual(arrow.handleSide, 0)
        XCTAssertTrue(arrow.isValid)
        let base = try XCTUnwrap(arrow.base)
        XCTAssertEqual(base.y, 10, accuracy: 1e-4, "on the open top face's boundary")
        XCTAssertEqual(simd_dot(arrow.direction, SIMD3(0, 1, 0)), 0, accuracy: 1e-5, "in the face's plane")
        XCTAssertEqual(simd_distance(arrow.origin, base + arrow.direction * 2), 0, accuracy: 1e-4)
        XCTAssertEqual(vm.extrudeArrowLabel?.hasExtent, false)

        XCTAssertTrue(vm.beginShellDrag())
        XCTAssertTrue(vm.shellDragActive)
        vm.updateShellDrag(delta: -3)
        XCTAssertEqual(vm.shellThickness, vm.gridSnappedLength(-1), accuracy: 1e-9)
        XCTAssertLessThan(vm.shellThickness, 0)
        waitUntil("outward preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        // Outward 1 mm, sharp: the new wall alone, 12·12·11 − 1000.
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.shellPreview?.brep)), 584, accuracy: 0.05)
        vm.updateShellDrag(delta: -2)
        XCTAssertEqual(vm.shellThickness, 0)
        XCTAssertEqual(vm.shellThickness.sign, .plus, "no -0")
        XCTAssertNil(vm.shellPreview)
        XCTAssertFalse(vm.canCommitShell)
        vm.updateShellDrag(delta: -1)
        waitUntil("inward preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        XCTAssertLessThan(OCCTKernel.volume(try XCTUnwrap(vm.shellPreview?.brep)), before, "inward removes")
        vm.endShellDrag()
        XCTAssertFalse(vm.shellDragActive)
        vm.cancelShell()
        XCTAssertNil(vm.shellDragStartThickness)
    }

    /// 10-cube, top open, 1 mm out: sharp 12·12·11 − 1000 = 584; round
    /// 500 + 20π + 2π/3. The sharp preview is never reused for round.
    func testShellCornerChangeRebuildsThePreview() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        openTopShell(vm, box)
        vm.shellThickness = -1
        waitUntil("sharp preview") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.shellPreview?.brep)), 584, accuracy: 0.05)
        vm.shellCorner = .round
        XCTAssertNotEqual(vm.shellLastBuilt?.corner, .round, "the sharp build is not the round one")
        waitUntil("round preview") { !vm.isSettlingShellPreview && vm.shellLastBuilt?.corner == .round }
        let round = 500 + 20 * Double.pi + 2 * Double.pi / 3
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.shellPreview?.brep)), round, accuracy: 0.05)
        vm.commitShell()
        waitUntil("committed") { vm.mode == .idle }
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: box.id)?.brep)),
                       round, accuracy: 0.05)
    }

    func testShellEditSeedsTheCornerAndCommitStoresIt() async throws {
        let vm = try makeViewModel()
        let boxID = ownedBox(vm)
        await vm.session.rebuildsSettled()
        vm.toggleSelection(of: boxID)
        await vm.session.rebuildsSettled()
        vm.beginShell()
        vm.shellCorner = .round
        tap(vm, from: SIMD3(0, 20, 0), toward: SIMD3(0, -1, 0))
        await vm.session.rebuildsSettled()
        vm.commitShell()
        await waitUntilAsync("committed") { vm.mode == .idle }
        await vm.session.rebuildsSettled()
        let node = try XCTUnwrap(vm.session.document.features.nodes.last)
        guard case let .shell(_, _, _, corner) = node.kind else { return XCTFail("shell node") }
        XCTAssertEqual(corner, .round)

        XCTAssertTrue(vm.beginShellEdit(node.id))
        XCTAssertEqual(vm.shellCorner, .round, "seeded from the node")
        vm.cancelShell()

        // A node written before corners (nil) edits as round.
        guard case let .shell(body, faces, thickness, _) = node.kind else { return XCTFail() }
        _ = vm.session.editFeature(node.id, to: .shell(body: body, openFaces: faces,
                                                   thickness: thickness, corner: nil)) {}
        await vm.session.rebuildsSettled()
        XCTAssertTrue(vm.beginShellEdit(node.id))
        XCTAssertEqual(vm.shellCorner, .round)
        vm.cancelShell()
        vm.toggleSelection(of: boxID)
        vm.beginShell()
        XCTAssertEqual(vm.shellCorner, .sharp, "a new shell starts sharp")
    }

    func testShellClearFacesDropsEveryOpenFaceAndMovesTheArrowToTheClosedAnchor() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        openTopShell(vm, box)
        let openBase = try XCTUnwrap(vm.pullArrowState?.base)
        vm.clearShellFaces()
        XCTAssertTrue(vm.shellSelectedFaces.isEmpty)
        let closedArrow = try XCTUnwrap(vm.pullArrowState)
        let closedBase = try XCTUnwrap(closedArrow.base)
        XCTAssertEqual(simd_distance(closedBase, SIMD3(0, 10, 0)), 0, accuracy: 1e-4)
        XCTAssertGreaterThan(simd_distance(closedBase, openBase), 1.0)
        XCTAssertEqual(simd_dot(closedArrow.direction, SIMD3(0, -1, 0)), 1, accuracy: 1e-5)
        waitUntil("closed preview lands") { !vm.isSettlingShellPreview && vm.shellPreview != nil }
    }

    func testShellPillTypedValueSetsSignedThicknessAndApplies() throws {
        let vm = try makeViewModel()
        let box = try analyticBox(vm)
        openTopShell(vm, box)
        vm.beginExtrudeArrowEdit()
        vm.commitExtrudeArrowEdit("0")
        XCTAssertEqual(vm.shellThickness, 0, "a typed 0 only sets it")
        XCTAssertEqual(vm.mode, .pickingShellFaces)
        XCTAssertFalse(vm.editingExtrudeArrow)
        vm.beginExtrudeArrowEdit()
        vm.commitExtrudeArrowEdit("-1")
        XCTAssertEqual(vm.shellThickness, AppSettings.shared.unit.mm(fromDisplay: -1), accuracy: 1e-9)
        waitUntil("committed") { vm.mode == .idle && !vm.isComputingShellCommit }
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: box.id)?.brep)),
                       584, accuracy: 0.05, "outward, sharp: the 12·12·11 − 1000 wall")
    }

    func testShellStepperStepsTheDisplayUnitWithoutFloatDust() {
        var value = 0.0
        for _ in 0..<7 { value = EditorViewModel.shellSteppedThickness(value, by: 1, unit: .millimeters) }
        XCTAssertEqual(value, 0.7)
        for _ in 0..<9 { value = EditorViewModel.shellSteppedThickness(value, by: -1, unit: .millimeters) }
        XCTAssertEqual(value, -0.2)
    }

    func testMeshOnlyShellRefusesAnOutwardWall() throws {
        let body = Body(name: "Box", transform: .identity,
                        euclidMesh: .primitive(.box(width: 10, depth: 10, height: 10)), revision: 1)
        XCTAssertNil(body.brep)
        let inputs = EditorViewModel.ShellPreviewInputs(
            source: body, thickness: -1, corner: .sharp, openPoints: [], openFaces: [])
        let built = EditorViewModel.buildShell(inputs, revision: 1)
        XCTAssertNil(built.body)
        XCTAssertTrue(built.isFinal)
        XCTAssertFalse(built.failure?.contains("thinner") ?? true)
    }

    // MARK: Analytic Booleans run directly off-main in OCCT

    func testAnalyticBooleanSkipsEuclidAndRunsOCCTOffMain() throws {
        let vm = try makeViewModel()
        let targetBrep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let target = try XCTUnwrap(STEPKit.body(from: targetBrep, name: "Target", revision: 1))
        let toolBrep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 6, depth: 6, height: 12), placement: .identity))
        var tool = try XCTUnwrap(STEPKit.body(from: toolBrep, name: "Tool", revision: 2))
        tool.transform = Transform3D(translation: SIMD3(4, 0, 0))
        vm.session.perform(CompositeCommand(title: "Seed", commands: [
            AddBodyCommand(body: target),
            AddBodyCommand(body: tool),
        ]))

        EditorViewModel.BooleanRunDebug.reset()
        vm.selection = [target.id]
        vm.armBoolean(.subtract)
        // Hit the tool outside target's x <= 5 bounds (tool spans x in [1, 7]).
        tap(vm, from: SIMD3(6.5, 20, 0), toward: SIMD3(0, -1, 0))
        XCTAssertEqual(vm.booleanTool?.secondary, [tool.id])
        XCTAssertTrue(vm.booleanPreviewComputing, "the preview runs off the main actor")
        waitUntil("preview lands") { vm.booleanCurrentResult != nil }

        XCTAssertEqual(EditorViewModel.BooleanRunDebug.occtOffMainCalls, 1)
        XCTAssertEqual(EditorViewModel.BooleanRunDebug.occtMainCalls, 0)
        XCTAssertEqual(EditorViewModel.BooleanRunDebug.euclidFallbackCalls, 0)
        vm.applyBodyTool()
        let result = try XCTUnwrap(vm.session.document.body(with: target.id))
        let resultBrep = try XCTUnwrap(result.brep)
        XCTAssertEqual(OCCTKernel.volume(resultBrep), 760, accuracy: 0.1)
        XCTAssertNil(vm.session.document.body(with: tool.id))
        XCTAssertEqual(vm.mode, .selected(target.id))
    }

    func testAnalyticBooleanCancellationLeavesDocumentUnchanged() throws {
        let vm = try makeViewModel()
        let targetBrep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let target = try XCTUnwrap(STEPKit.body(from: targetBrep, name: "Target", revision: 1))
        let toolBrep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 6, depth: 6, height: 12), placement: .identity))
        var tool = try XCTUnwrap(STEPKit.body(from: toolBrep, name: "Tool", revision: 2))
        tool.transform = Transform3D(translation: SIMD3(4, 0, 0))
        vm.session.perform(CompositeCommand(title: "Seed", commands: [
            AddBodyCommand(body: target),
            AddBodyCommand(body: tool),
        ]))

        EditorViewModel.BooleanRunDebug.reset()
        EditorViewModel.BooleanRunDebug.buildDelay = 0.3
        vm.selection = [target.id]
        vm.armBoolean(.subtract)
        tap(vm, from: SIMD3(6.5, 20, 0), toward: SIMD3(0, -1, 0))
        // Apply waits for the running preview; Cancel leaves the tool.
        vm.applyBodyTool()
        XCTAssertTrue(vm.isComputingBoolean)
        vm.cancelBodyTool()
        XCTAssertFalse(vm.isComputingBoolean)
        XCTAssertEqual(vm.mode, .idle)

        let settled = expectation(description: "cancelled task drains")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { settled.fulfill() }
        wait(for: [settled], timeout: 5)

        let afterTarget = try XCTUnwrap(vm.session.document.body(with: target.id))
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(afterTarget.brep)), 1000, accuracy: 1e-6)
        XCTAssertNotNil(vm.session.document.body(with: tool.id))
    }
    #endif
}
