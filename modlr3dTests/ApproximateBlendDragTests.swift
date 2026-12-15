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
        EditorViewModel.BlendPreviewDebug.reset()
        ApproximatePreview.Debug.reset()
        #endif
        super.tearDown()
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

    func testFilletPauseBuildsOnceOffMainAndClearsApproximation() throws {
        try assertPauseBuildsOnce(kind: .fillet)
    }

    func testChamferPauseBuildsOnceOffMainAndClearsApproximation() throws {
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
                && vm.approximateBlendPreview == nil
        }
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.main, 0)
        XCTAssertNotNil(vm.blendPreview?.brep)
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

    func testRefusalHoldFollowedByValidDragSettlesAtValidValue() throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()

        vm.blendValue = 2.0
        waitUntil("2.0 pause lands") {
            vm.blendPreview != nil && !vm.blendPreviewHeld && vm.approximateBlendPreview == nil
        }

        vm.blendValue = 100.0
        waitUntil("refusal hold lands") {
            vm.blendPreviewHeld && vm.approximateBlendPreview == nil
        }

        EditorViewModel.approxPauseDelay = 10
        vm.blendValue = 3.0
        XCTAssertNotNil(vm.approximateBlendPreview)
        vm.endBlendDrag()
        waitUntil("valid release settles") {
            !vm.isSettlingBlendDrag && vm.blendValue == 3.0 && !vm.blendPreviewHeld
        }
        XCTAssertNil(vm.approximateBlendPreview)
        XCTAssertNotNil(vm.blendPreview?.brep)
    }

    func testSceneDrawablesForConvexApproximateBlendGhostSourceAndShowStrip() throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginBlendDrag())

        vm.blendValue = 2.0
        XCTAssertNotNil(vm.approximateBlendPreview)

        let source = try XCTUnwrap(vm.scene.bodies.first { $0.id == body.id })
        let slab = try XCTUnwrap(vm.scene.bodies.first { $0.id != body.id })
        XCTAssertEqual(source.carvedBy, slab.id)
        XCTAssertEqual(source.selectionState, SelectionStateNone.rawValue)
        XCTAssertFalse(source.isGhost)
        XCTAssertTrue(slab.isGhost)
        XCTAssertTrue(slab.isTranslucent)
        XCTAssertEqual(slab.baseColor, source.baseColor)
        XCTAssertGreaterThan(slab.renderMesh.triangleCount, 0)
        // The two tangent lines of the blend; the source keeps its edges.
        XCTAssertTrue(slab.isApproxSlab)
        XCTAssertEqual(slab.edges?.segmentCount, 2)
        XCTAssertEqual(source.edges?.segmentCount, body.edges.segmentCount)
    }
    #endif
}
