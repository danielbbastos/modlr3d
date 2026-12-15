//
//  ApproximateFaceDragTests.swift
//  modlr3dTests
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class ApproximateFaceDragTests: XCTestCase {

    private static var retained: [AnyObject] = []
    private static let plateURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/STEP/armrest-base-plate.step")

    override func tearDown() {
        #if DEBUG
        waitUntil("in-flight jobs finish") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
        }
        EditorViewModel.approxPauseDelay = 0.2
        EditorViewModel.FacePreviewDebug.reset()
        ApproximatePreview.Debug.reset()
        #endif
        super.tearDown()
    }

    private func endCap(of body: Body) throws -> PlanarFace {
        let mesh = body.render
        var seen = Set<Int>()
        for t in 0..<mesh.triangleCount where !seen.contains(t) {
            guard let face = FaceTopology.planarFace(in: mesh, seedTriangle: t) else {
                seen.insert(t)
                continue
            }
            seen.formUnion(face.triangles)
            let c = KernelOps.faceCentroidPoint(face)
            if face.normal.z < -0.99, abs(c.z - 17) < 0.01, c.x < 4.5 { return face }
        }
        throw XCTSkip("no end cap at z = 17")
    }

    private func editor() throws -> (EditorViewModel, Body) {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Approx Face Drag")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        vm.importSTEP(data: try Data(contentsOf: Self.plateURL), fileName: "plate.step")
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        return (vm, body)
    }

    private func tapCap(_ vm: EditorViewModel, _ body: Body, pushPull: Bool) throws {
        let c = KernelOps.faceCentroidPoint(try endCap(of: body))
        let target = SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
        vm.mode = .idle
        vm.handle(.tap(ray: Ray(origin: target + SIMD3(0, 0, -40), direction: SIMD3(0, 0, 1))))
        guard case .faceSelected = vm.mode else { return XCTFail("got \(vm.mode)") }
        if pushPull {
            vm.toolContext?.offsetTargets = []
        }
    }

    private func capDragRay(_ body: Body) throws -> Ray {
        let c = KernelOps.faceCentroidPoint(try endCap(of: body))
        return Ray(origin: SIMD3(Float(c.x) - 40, Float(c.y), Float(c.z)), direction: SIMD3(1, 0, 0))
    }

    private func bodyVolume(_ vm: EditorViewModel, _ id: BodyID) throws -> Double {
        let brep = try XCTUnwrap(vm.session.document.bodies.first { $0.id == id }?.brep)
        return OCCTKernel.volume(brep)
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
    func testOffsetFaceDragTicksNeverReachKernel() throws {
        try assertDragTicksNeverReachKernel(pushPull: false)
    }

    func testPushPullDragTicksNeverReachKernel() throws {
        try assertDragTicksNeverReachKernel(pushPull: true)
    }

    private func assertDragTicksNeverReachKernel(pushPull: Bool) throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: pushPull)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        ApproximatePreview.Debug.reset()

        for i in 1...10 {
            vm.setExtrudeDistance(Double(i) * 0.5)
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 0)
        XCTAssertEqual(ApproximatePreview.Debug.prismCount, 10)
        XCTAssertEqual(vm.approximateFacePreview?.distance, 5.0)
        XCTAssertEqual(vm.approximateFacePreview?.isAdditive, true)
        XCTAssertNil(vm.toolContext?.preview)
        XCTAssertNil(vm.toolContext?.lastBuiltDistance)
    }

    func testOffsetFacePauseBuildsOnceAndClearsApproximation() throws {
        try assertPauseBuildsOnce(pushPull: false)
    }

    func testPushPullPauseBuildsOnceAndClearsApproximation() throws {
        try assertPauseBuildsOnce(pushPull: true)
    }

    private func assertPauseBuildsOnce(pushPull: Bool) throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: pushPull)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()

        vm.setExtrudeDistance(2)
        XCTAssertNotNil(vm.approximateFacePreview)
        waitUntil("pause exact preview lands") {
            vm.toolContext?.lastBuiltDistance == 2 && vm.approximateFacePreview == nil
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 1)
        XCTAssertNotNil(vm.toolContext?.preview?.brep)
    }

    func testOffsetFaceReleaseLandsExactAndClearsApproximation() throws {
        try assertReleaseLandsExact(pushPull: false)
    }

    func testPushPullReleaseLandsExactAndClearsApproximation() throws {
        try assertReleaseLandsExact(pushPull: true)
    }

    private func assertReleaseLandsExact(pushPull: Bool) throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: pushPull)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()

        vm.setExtrudeDistance(1)
        vm.setExtrudeDistance(2)
        vm.setExtrudeDistance(3)
        vm.endToolDrag()

        waitUntil("release settles exact preview") {
            !vm.isSettlingFaceDrag && vm.toolContext?.lastBuiltDistance == 3
        }
        XCTAssertNil(vm.approximateFacePreview)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        XCTAssertNotNil(vm.toolContext?.preview?.brep)
    }

    func testCommitDuringApproximateOffsetFaceCommitsExactBRep() throws {
        try assertCommitDuringApproximateCommitsExactBRep(pushPull: false)
    }

    func testCommitDuringApproximatePushPullCommitsExactBRep() throws {
        try assertCommitDuringApproximateCommitsExactBRep(pushPull: true)
    }

    private func assertCommitDuringApproximateCommitsExactBRep(pushPull: Bool) throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        let cap = try endCap(of: body)
        let expectedExact = try OCCTKernel.pushPullResult(
            try XCTUnwrap(body.brep), face: cap, render: body.render, distance: 2).get()
        let expectedVolume = OCCTKernel.volume(expectedExact)

        try tapCap(vm, body, pushPull: pushPull)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        XCTAssertNotNil(vm.approximateFacePreview)
        XCTAssertNil(vm.toolContext?.preview)

        vm.commitTool()
        waitUntil("commit completes") { !vm.isComputingFaceCommit && vm.toolContext == nil }

        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        let committedBrep = try XCTUnwrap(committed.brep)
        XCTAssertGreaterThan(OCCTKernel.volume(committedBrep), before)
        XCTAssertEqual(OCCTKernel.volume(committedBrep), expectedVolume, accuracy: 1e-2)
        XCTAssertNil(vm.approximateFacePreview)
    }

    func testCancelClearsApproximationAndCancelsPauseTimer() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()

        vm.setExtrudeDistance(2)
        XCTAssertNotNil(vm.approximateFacePreview)
        vm.cancelTool()
        XCTAssertNil(vm.approximateFacePreview)
        XCTAssertNil(vm.toolContext)

        let waited = expectation(description: "wait past pause delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { waited.fulfill() }
        wait(for: [waited], timeout: 2)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 0)
    }

    func testSubtractiveDragMarksApproximatePreviewNotAdditive() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(-2)
        let approx = try XCTUnwrap(vm.approximateFacePreview)
        XCTAssertEqual(approx.isAdditive, false)
        XCTAssertEqual(approx.distance, -2)

        // The source stays, in its own look and carrying the carve; the
        // removed slab is the grey ghost - never a red or green tint.
        let source = try XCTUnwrap(vm.scene.bodies.first { $0.id == body.id })
        let slab = try XCTUnwrap(vm.scene.bodies.first { $0.id != body.id })
        XCTAssertEqual(source.carvedBy, slab.id)
        XCTAssertEqual(source.selectionState, SelectionStateNone.rawValue)
        XCTAssertFalse(source.isGhost)
        XCTAssertFalse(source.isTranslucent)
        XCTAssertTrue(slab.isGhost)
        XCTAssertTrue(slab.isTranslucent)
        XCTAssertEqual(slab.baseColor, source.baseColor)
        XCTAssertGreaterThan(slab.renderMesh.triangleCount, 0)
        XCTAssertEqual(vm.scene.bodies.filter { $0.isGhost }.count, 1)
        // The ghost slab carries the result's edges (its new rim, at least);
        // the source keeps its own, to be masked by the carve in the renderer.
        XCTAssertTrue(slab.isApproxSlab)
        XCTAssertGreaterThan(slab.edges?.segmentCount ?? 0, 0)
        XCTAssertEqual(source.edges?.segmentCount, body.edges.segmentCount)
    }

    func testAdditiveDragDrawsOpaqueSlabInSourceLookWithoutSelectionTint() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        XCTAssertEqual(vm.approximateFacePreview?.isAdditive, true)

        let source = try XCTUnwrap(vm.scene.bodies.first { $0.id == body.id })
        let slab = try XCTUnwrap(vm.scene.bodies.first { $0.id != body.id })
        XCTAssertEqual(source.selectionState, SelectionStateNone.rawValue)
        XCTAssertNil(source.carvedBy)
        XCTAssertFalse(slab.isTranslucent)
        XCTAssertFalse(slab.isGhost)
        XCTAssertFalse(slab.isSeeThrough)
        XCTAssertEqual(slab.selectionState, SelectionStateNone.rawValue)
        XCTAssertEqual(slab.baseColor, source.baseColor)
        XCTAssertEqual(slab.material?.baseColor, source.material?.baseColor)
        XCTAssertGreaterThan(slab.renderMesh.triangleCount, 0)
        XCTAssertTrue(slab.isApproxSlab)
        XCTAssertGreaterThan(slab.edges?.segmentCount ?? 0, 0)
        XCTAssertGreaterThan(source.edges?.segmentCount ?? 0, 0)
        // The face's flush old rim is gone from the source's edges while it grows.
        XCTAssertLessThan(source.edges?.segmentCount ?? .max, body.edges.segmentCount)
    }

    func testFacePrismDragTicksNeverReachKernel() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        ApproximatePreview.Debug.reset()

        for i in 1...10 {
            vm.setExtrudeDistance(Double(i) * 0.5)
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 0)
        XCTAssertEqual(ApproximatePreview.Debug.prismCount, 10)
        XCTAssertEqual(vm.approximateFacePreview?.distance, 5.0)
        XCTAssertEqual(vm.approximateFacePreview?.isAdditive, true)
        XCTAssertNil(vm.toolContext?.preview)
        XCTAssertNil(vm.toolContext?.lastBuiltDistance)
    }

    func testFacePrismPauseBuildsOnceAndClearsApproximation() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()

        vm.setExtrudeDistance(2)
        XCTAssertNotNil(vm.approximateFacePreview)
        waitUntil("pause exact prism preview lands") {
            vm.toolContext?.lastBuiltDistance == 2 && vm.approximateFacePreview == nil
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 1)
        XCTAssertEqual(vm.toolContext?.previewReplacesSource, true)
        XCTAssertNotNil(vm.toolContext?.preview?.brep)
    }

    func testFacePrismDragAwayAndBackToPausedDistancePreservesPreviewReplacesSource() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))

        vm.setExtrudeDistance(2)
        waitUntil("2 mm pause lands") {
            vm.toolContext?.lastBuiltDistance == 2 && vm.approximateFacePreview == nil
        }
        let pausedBrep = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertFalse(OCCTKernel.isKnownValid(pausedBrep))

        EditorViewModel.approxPauseDelay = 10
        EditorViewModel.FacePreviewDebug.reset()
        vm.setExtrudeDistance(3)
        vm.setExtrudeDistance(2)
        XCTAssertEqual(vm.toolContext?.previewReplacesSource, true)
        vm.endToolDrag()
        waitUntil("settled") { !vm.isSettlingFaceDrag }

        XCTAssertNil(vm.approximateFacePreview)
        XCTAssertEqual(vm.toolContext?.previewReplacesSource, true)
        XCTAssertEqual(vm.toolContext?.lastBuiltDistance, 2)
        let settledBrep = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertTrue(OCCTKernel.isKnownValid(settledBrep))
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 1)
    }

    func testFacePrismCommitDuringApproximateCommitsExactBRep() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        XCTAssertNotNil(vm.approximateFacePreview)
        XCTAssertNil(vm.toolContext?.preview)

        vm.commitTool()
        waitUntil("commit completes") { !vm.isComputingFaceCommit && vm.toolContext == nil }

        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        let committedBrep = try XCTUnwrap(committed.brep)
        XCTAssertGreaterThan(OCCTKernel.volume(committedBrep), before)
        XCTAssertNil(vm.approximateFacePreview)
    }
    #endif
}
