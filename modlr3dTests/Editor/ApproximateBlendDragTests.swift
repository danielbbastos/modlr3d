//
//  ApproximateBlendDragTests.swift
//  modlr3dTests
//
//  Step 2b: Fillet and Chamfer drag ticks build pure-mesh approximate strips
//  without touching OCCT; pause and release land the exact B-rep result off
//  the main actor.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class ApproximateBlendDragTests: XCTestCase {

    private static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        waitUntil("in-flight blend jobs finish") {
            EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
        }
        EditorViewModel.approxPauseDelay = 0.2
        EditorViewModel.exactBlendDragBudget = 0.12
        EditorViewModel.BlendPreviewDebug.reset()
        ApproximatePreview.Debug.reset()
        #endif
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        #if DEBUG
        // These tests cover the approximate (slow-body) path; the fast exact
        // per-tick path forces itself back on with a positive budget.
        EditorViewModel.exactBlendDragBudget = 0
        #endif
    }

    private func editor() throws -> (EditorViewModel, Body) {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Approx Blend Drag")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 30, depth: 30, height: 12), placement: .identity))
        let body = try XCTUnwrap(STEPKit.body(from: brep, name: "Block", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        return (vm, body)
    }

    private func pickTopFrontEdge(_ vm: EditorViewModel, body: Body, kind: BlendKind) throws {
        vm.selection = [body.id]
        vm.beginBlend(kind)
        // Top-front edge runs along x at y = 12, z = 15.
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 30, 14.9), direction: SIMD3(0, -1, 0))))
        XCTAssertFalse(vm.blendSelectedEdges.isEmpty, "edge must be selected")
    }

    private func bodyVolume(_ vm: EditorViewModel, _ id: BodyID) throws -> Double {
        OCCTKernel.volume(try XCTUnwrap(vm.session.document.bodies.first { $0.id == id }?.brep))
    }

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

    #if DEBUG
    func testFilletDragTicksNeverReachKernel() throws {
        try assertDragTicksNeverReachKernel(kind: .fillet)
    }

    func testChamferDragTicksNeverReachKernel() throws {
        try assertDragTicksNeverReachKernel(kind: .chamfer)
    }

    private func assertDragTicksNeverReachKernel(kind: BlendKind) throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: kind)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()
        ApproximatePreview.Debug.reset()

        for i in 1...10 {
            vm.blendValue = Double(i) * 0.25 + 1.0
        }
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0)
        XCTAssertEqual(ApproximatePreview.Debug.blendStripCount, 10)
        let approx = try XCTUnwrap(vm.approximateBlendPreview)
        XCTAssertEqual(approx.kind, kind)
        XCTAssertEqual(approx.value, 3.5, accuracy: 1e-9)
        XCTAssertFalse(approx.isAdditive)
    }

    func testFilletPauseBuildsOnceOffMainAndKeepsMeshResultMidDrag() throws {
        try assertPauseBuildsOnce(kind: .fillet)
    }

    func testChamferPauseBuildsOnceOffMainAndKeepsMeshResultMidDrag() throws {
        try assertPauseBuildsOnce(kind: .chamfer)
    }

    private func assertPauseBuildsOnce(kind: BlendKind) throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: kind)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()

        vm.blendValue = 2.5
        XCTAssertNotNil(vm.approximateBlendPreview)
        waitUntil("pause exact blend lands") {
            EditorViewModel.BlendPreviewDebug.counts.all == 1
                && EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
                && vm.approximateBlendResult != nil
        }
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.main, 0)
        XCTAssertNotNil(vm.blendPreview?.brep)
        // The exact preview only validates: the pen is down, so the mesh
        // result stays on screen until the drag settles.
        XCTAssertNotNil(vm.approximateBlendPreview)
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == vm.blendPreview?.id })
        vm.endBlendDrag()
        waitUntil("release settles") { !vm.isSettlingBlendDrag }
        XCTAssertNil(vm.approximateBlendPreview)
        XCTAssertNil(vm.approximateBlendResult)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == vm.blendPreview?.id })
    }

    func testReleaseLandsExactAndClearsApproximation() throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()

        vm.blendValue = 1.5
        vm.blendValue = 2.0
        vm.blendValue = 2.75
        vm.endBlendDrag()

        waitUntil("release settles exact blend") {
            !vm.isSettlingBlendDrag && vm.blendValue == 2.75 && vm.approximateBlendPreview == nil
        }
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.main, 0)
        XCTAssertNotNil(vm.blendPreview?.brep)
    }

    /// The mesh result stays up while a slow release settles. A tap just off
    /// the body beside another edge then still adds that edge.
    func testTapBesideAnotherEdgeWhileTheReleaseSettlesAddsIt() throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())
        vm.blendValue = 2.0
        waitUntil("the mesh result shows") { vm.approximateBlendResult != nil }
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0.3
        defer { EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0 }
        vm.endBlendDrag()
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0
        XCTAssertTrue(vm.isSettlingBlendDrag)
        XCTAssertNotNil(vm.approximateBlendResult, "the mesh result is still up")

        vm.tapInput = .pencil
        defer { vm.tapInput = .pointer }
        // 6 pt outside the right face (x = 15), from above.
        vm.handle(.tap(ray: Ray(origin: SIMD3(15.06, 30, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.blendSelectedEdges.count, 2)
        XCTAssertEqual(vm.blendSelectedEdges.last?.midpoint.x ?? 0, 15, accuracy: 1e-3)
        waitUntil("both edges are built") { !vm.isSettlingBlendDrag && vm.blendPreview != nil }
        XCTAssertNil(vm.approximateBlendResult)
        XCTAssertTrue(vm.canCommitBlend)
        XCTAssertEqual(vm.blendValue, 2.0, accuracy: 1e-9)
    }

    func testCommitDuringApproximateFrameCommitsExactBRep() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .chamfer)
        let brep = try XCTUnwrap(body.brep)
        let mid = try XCTUnwrap(vm.blendSelectedEdges.first?.midpoint)
        let midD = SIMD3<Double>(Double(mid.x), Double(mid.y), Double(mid.z))
        let expectedBrep = try OCCTKernel.chamferResult(
            brep, at: [midD], distance: 3.0, tolerance: OCCTKernel.matchTolerance(for: brep)).get()
        let expectedVolume = OCCTKernel.volume(expectedBrep)

        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())
        vm.blendValue = 3.0
        XCTAssertNotNil(vm.approximateBlendPreview)

        vm.commitBlend()
        waitUntil("commit completes") {
            if case .pickingBlendEdges = vm.mode { return false }
            return !vm.isComputingBlendCommit
        }

        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        let committedBrep = try XCTUnwrap(committed.brep)
        XCTAssertLessThan(OCCTKernel.volume(committedBrep), before)
        XCTAssertEqual(OCCTKernel.volume(committedBrep), expectedVolume, accuracy: 1e-2)
        XCTAssertNil(vm.approximateBlendPreview)
    }

    func testCancelClearsApproximationAndCancelsPauseTimer() throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()

        vm.blendValue = 2.0
        XCTAssertNotNil(vm.approximateBlendPreview)
        vm.cancelBlend()
        XCTAssertNil(vm.approximateBlendPreview)
        if case .pickingBlendEdges = vm.mode { XCTFail("blend must close on cancel") }

        let waited = expectation(description: "wait past pause delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { waited.fulfill() }
        wait(for: [waited], timeout: 2)
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0)
    }

    func testOpenKindDragCrossingZeroSwitchesApproximationKindWithZeroKernelCalls() throws {
        let (vm, _) = try editor()
        vm.mode = .idle
        // Tap right next to the top-front edge (y = 12, z = 15) to enter open-kind mode.
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 30, 14.99), direction: SIMD3(0, -1, 0))))
        XCTAssertTrue(vm.blendKindOpen)
        XCTAssertFalse(vm.blendSelectedEdges.isEmpty)

        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()
        ApproximatePreview.Debug.reset()

        vm.updateBlendDrag(delta: -2.0)
        XCTAssertEqual(vm.approximateBlendPreview?.kind, .fillet)
        XCTAssertEqual(vm.approximateBlendPreview?.value ?? 0, 2.0, accuracy: 1e-9)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)

        vm.updateBlendDrag(delta: 3.0)
        XCTAssertEqual(vm.approximateBlendPreview?.kind, .chamfer)
        XCTAssertEqual(vm.approximateBlendPreview?.value ?? 0, 3.0, accuracy: 1e-9)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0)
        XCTAssertEqual(ApproximatePreview.Debug.blendStripCount, 2)
    }

    func testRefusalThenBackBelowItSettlesAtTheValidValue() throws {
        let snap = AppSettings.shared.snapToGrid
        AppSettings.shared.snapToGrid = false
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()

        vm.updateBlendDrag(delta: 1.0)
        waitUntil("2.0 pause lands") {
            vm.blendPreview != nil && !vm.blendDragPastLimit
        }

        vm.updateBlendDrag(delta: 99.0)
        waitUntil("refusal turns the arrow red") {
            vm.blendDragPastLimit && vm.approximateBlendPreview == nil
        }
        XCTAssertNil(vm.blendPreview)
        XCTAssertEqual(vm.pullArrowState?.isValid, false)

        EditorViewModel.approxPauseDelay = 10
        vm.updateBlendDrag(delta: 2.0)
        XCTAssertFalse(vm.blendDragPastLimit)
        XCTAssertEqual(vm.blendValue, 3.0, accuracy: 1e-9)
        XCTAssertNotNil(vm.approximateBlendPreview)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
        vm.endBlendDrag()
        waitUntil("valid release settles") {
            !vm.isSettlingBlendDrag && vm.blendValue == 3.0 && !vm.isDraggingBlendSize
        }
        XCTAssertNil(vm.approximateBlendPreview)
        XCTAssertNotNil(vm.blendPreview?.brep)
    }

    func testSceneDrawablesForConvexApproximateBlendHideSourceAndShowMeshResult() throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())

        vm.blendValue = 2.0
        XCTAssertNotNil(vm.approximateBlendPreview)
        waitUntil("mesh result lands") { vm.approximateBlendResult?.value == 2.0 }

        // The result stands in for the body, opaque; the document body is
        // the one ghost.
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == body.id })
        let solids = vm.scene.bodies.filter { !$0.isGhost && !$0.isTranslucent }
        XCTAssertEqual(solids.count, 1)
        let result = try XCTUnwrap(solids.first)
        XCTAssertEqual(result.selectionState, SelectionStateNone.rawValue)
        XCTAssertGreaterThan(result.renderMesh.triangleCount, 0)
        XCTAssertGreaterThan(result.edges?.segmentCount ?? 0, 0)
        let ghosts = vm.scene.bodies.filter { $0.isGhost }
        XCTAssertEqual(ghosts.count, 1)
        XCTAssertNotEqual(ghosts[0].id, result.id)
        XCTAssertEqual(ghosts[0].renderMesh.triangleCount, body.render.triangleCount)
        // The wedge the round removes shrinks the 30 x 12 x 30 block's mesh volume.
        XCTAssertLessThan(meshVolume(result.renderMesh), meshVolume(body.render))
    }

    func testFastBodyDragShowsExactPreviewEachTick() throws {
        EditorViewModel.exactBlendDragBudget = 60
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()

        vm.blendValue = 2.0
        // The stopgap shows until the first exact result lands.
        XCTAssertNotNil(vm.approximateBlendPreview)
        waitUntil("first exact tick lands") {
            EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
                && vm.blendLastBuilt.map { abs($0.value - 2.0) < 1e-9 } == true
        }
        XCTAssertTrue(vm.isDraggingBlendSize)
        XCTAssertNil(vm.approximateBlendPreview)
        XCTAssertEqual(vm.blendLastBuilt?.value ?? -1, 2.0, accuracy: 1e-9)
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.main, 0)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == vm.blendPreview?.id })
        let first = try XCTUnwrap(vm.blendPreview?.meshRevision)

        vm.blendValue = 3.0
        // No stopgap once an exact result showed; the old one stays meanwhile.
        XCTAssertNil(vm.approximateBlendPreview)
        XCTAssertNotNil(vm.blendPreview)
        waitUntil("second exact tick lands") {
            EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
                && vm.blendLastBuilt.map { abs($0.value - 3.0) < 1e-9 } == true
        }
        XCTAssertTrue(vm.isDraggingBlendSize)
        XCTAssertNil(vm.approximateBlendPreview)
        XCTAssertNotEqual(vm.blendPreview?.meshRevision, first)
        vm.endBlendDrag()
        waitUntil("release settles") { !vm.isSettlingBlendDrag }
        XCTAssertNotNil(vm.blendPreview?.brep)
    }

    func testSlowBodyDragStaysOnApproximation() throws {
        EditorViewModel.exactBlendDragBudget = 0.05
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0.2
        defer { EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0 }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0.2

        vm.blendValue = 2.0
        waitUntil("slow exact tick lands") {
            EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
                && vm.blendLastBuilt.map { abs($0.value - 2.0) < 1e-9 } == true
        }
        XCTAssertTrue(vm.blendDragExactTooSlow)
        XCTAssertNotNil(vm.approximateBlendPreview, "slow body keeps the approximation")
        let before = EditorViewModel.BlendPreviewDebug.counts.all
        vm.blendValue = 2.5
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, before, "no exact job per tick")
        XCTAssertEqual(try XCTUnwrap(vm.approximateBlendPreview).value, 2.5, accuracy: 1e-9)
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.previewJobsInFlight, 0)
        vm.endBlendDrag()
        waitUntil("release settles") { !vm.isSettlingBlendDrag }
        XCTAssertNil(vm.approximateBlendPreview)
    }

    private func meshVolume(_ mesh: RenderMesh) -> Double {
        var volume = 0.0
        for t in 0..<mesh.triangleCount {
            let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            volume += simd_dot(a, simd_cross(b, c)) / 6
        }
        return abs(volume)
    }
    #endif
}
