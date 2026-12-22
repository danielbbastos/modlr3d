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

    private static var retained: [EditorViewModel] = []
    private static let plateURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/STEP/armrest-base-plate.step")

    override func setUp() {
        super.setUp()
        #if DEBUG
        // These tests cover the approximate (slow-body) path; the fast exact
        // per-tick path forces itself back on with a positive budget.
        EditorViewModel.exactFaceDragBudget = 0
        #endif
    }

    override func tearDown() {
        #if DEBUG
        // A drag left open keeps its pause timer: on a retained view model it
        // would fire during a later test and add to that test's build count.
        Self.retained.forEach { $0.cancelTool() }
        waitUntil("in-flight jobs finish") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
        }
        EditorViewModel.approxPauseDelay = 0.2
        EditorViewModel.exactFaceDragBudget = 0.12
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

    /// Enclosed volume of a closed triangle mesh (divergence theorem).
    private func meshVolume(_ mesh: RenderMesh) -> Double {
        var total = 0.0
        for t in 0..<mesh.triangleCount {
            let a = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3])])
            let b = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 1])])
            let c = SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + 2])])
            total += simd_dot(a, simd_cross(b, c)) / 6
        }
        return abs(total)
    }

    #if DEBUG
    func testFastOffsetFaceDragShowsExactPreviewEachTick() throws {
        try assertFastDragShowsExactEachTick(pushPull: false)
    }

    func testFastPushPullDragShowsExactPreviewEachTick() throws {
        try assertFastDragShowsExactEachTick(pushPull: true)
    }

    private func assertFastDragShowsExactEachTick(pushPull: Bool) throws {
        EditorViewModel.exactFaceDragBudget = 60
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: pushPull)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()

        vm.setExtrudeDistance(1.0)
        // The stopgap shows until the first exact result lands.
        XCTAssertNotNil(vm.approximateFacePreview)
        waitUntil("first exact tick lands") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
                && vm.toolContext?.lastBuiltDistance.map { abs($0 - 1.0) < 1e-9 } == true
        }
        XCTAssertNil(vm.approximateFacePreview)
        XCTAssertNotNil(vm.toolContext?.preview)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        XCTAssertFalse(vm.faceDragExactTooSlow)
        let first = try XCTUnwrap(vm.toolContext?.preview?.meshRevision)

        vm.setExtrudeDistance(2.0)
        // No stopgap once an exact result showed; the old one stays meanwhile.
        XCTAssertNil(vm.approximateFacePreview)
        XCTAssertNotNil(vm.toolContext?.preview)
        waitUntil("second exact tick lands") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
                && vm.toolContext?.lastBuiltDistance.map { abs($0 - 2.0) < 1e-9 } == true
        }
        XCTAssertNil(vm.approximateFacePreview)
        XCTAssertNotEqual(vm.toolContext?.preview?.meshRevision, first)
        vm.endToolDrag()
        waitUntil("release settles") { !vm.isSettlingFaceDrag }
        XCTAssertNotNil(vm.toolContext?.preview?.brep)
    }

    func testFastFacePrismDragSkipsMainActorPrismAfterFirstExact() throws {
        EditorViewModel.exactFaceDragBudget = 60
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()

        vm.setExtrudeDistance(1.0)
        waitUntil("first exact tick lands") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
                && vm.toolContext?.lastBuiltDistance.map { abs($0 - 1.0) < 1e-9 } == true
        }
        XCTAssertFalse(vm.faceDragExactTooSlow)
        XCTAssertEqual(vm.toolContext?.previewReplacesSource, true)
        let first = try XCTUnwrap(vm.toolContext?.preview?.meshRevision)

        vm.setExtrudeDistance(2.0)
        // No Euclid prism this tick: the held exact result shows meanwhile.
        XCTAssertNil(vm.toolContext?.prismTool)
        XCTAssertEqual(vm.toolContext?.preview?.meshRevision, first)
        XCTAssertEqual(vm.toolContext?.previewReplacesSource, true)
        XCTAssertNil(vm.approximateFacePreview)
        waitUntil("second exact tick lands") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
                && vm.toolContext?.lastBuiltDistance.map { abs($0 - 2.0) < 1e-9 } == true
        }
        XCTAssertNotEqual(vm.toolContext?.preview?.meshRevision, first)
        XCTAssertEqual(vm.toolContext?.isPendingValid, true)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        vm.endToolDrag()
        waitUntil("release settles") { !vm.isSettlingFaceDrag }
        XCTAssertNotNil(vm.toolContext?.preview?.brep)
    }

    /// Crossing zero never holds the other side's result: a grown prism
    /// result is not shown while the drag now cuts.
    func testFastFacePrismDragNeverHoldsAResultAcrossZero() throws {
        EditorViewModel.exactFaceDragBudget = 60
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()

        vm.setExtrudeDistance(2.0)
        waitUntil("grown exact result lands") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
                && vm.toolContext?.lastBuiltDistance.map { abs($0 - 2.0) < 1e-9 } == true
        }
        XCTAssertEqual(vm.toolContext?.previewReplacesSource, true)
        let grown = try XCTUnwrap(vm.toolContext?.preview?.meshRevision)

        vm.setExtrudeDistance(-2.0)
        XCTAssertNotEqual(vm.toolContext?.preview?.meshRevision, grown)
        XCTAssertEqual(vm.toolContext?.previewReplacesSource, false)
        waitUntil("cut exact result lands") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
                && vm.toolContext?.lastBuiltDistance.map { abs($0 + 2.0) < 1e-9 } == true
        }
        XCTAssertEqual(vm.toolContext?.previewReplacesSource, true)
        vm.endToolDrag()
        waitUntil("release settles") { !vm.isSettlingFaceDrag }
    }

    func testSameSideNeedsABuiltDistanceOnTheSameSideOfZero() {
        XCTAssertTrue(EditorViewModel.sameSide(2, 1))
        XCTAssertTrue(EditorViewModel.sameSide(-2, -0.5))
        XCTAssertFalse(EditorViewModel.sameSide(2, -1))
        XCTAssertFalse(EditorViewModel.sameSide(-1, 3))
        XCTAssertFalse(EditorViewModel.sameSide(nil, 1))
    }

    func testSlowOffsetFaceDragStaysOnApproximation() throws {
        EditorViewModel.exactFaceDragBudget = 0.05
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        EditorViewModel.FacePreviewDebug.previewBuildDelay = 0.2

        vm.setExtrudeDistance(1.0)
        waitUntil("slow exact tick lands") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
                && vm.toolContext?.lastBuiltDistance.map { abs($0 - 1.0) < 1e-9 } == true
        }
        XCTAssertTrue(vm.faceDragExactTooSlow)
        XCTAssertNotNil(vm.approximateFacePreview, "slow body keeps the approximation")
        let before = EditorViewModel.FacePreviewDebug.counts.all
        vm.setExtrudeDistance(1.5)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, before, "no exact job per tick")
        XCTAssertEqual(try XCTUnwrap(vm.approximateFacePreview).distance, 1.5, accuracy: 1e-9)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.previewJobsInFlight, 0)
        vm.endToolDrag()
        waitUntil("release settles") { !vm.isSettlingFaceDrag }
        XCTAssertNil(vm.approximateFacePreview)
    }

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

    func testOffsetFacePauseBuildsOnceAndKeepsMeshResultMidDrag() throws {
        try assertPauseBuildsOnce(pushPull: false)
    }

    func testPushPullPauseBuildsOnceAndKeepsMeshResultMidDrag() throws {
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
        waitUntil("pause exact preview and mesh result land") {
            vm.toolContext?.lastBuiltDistance == 2 && vm.approximateFaceResult != nil
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 1)
        XCTAssertNotNil(vm.toolContext?.preview?.brep)
        // The exact preview feeds validation only: while the pen is down the
        // scene keeps the mesh result.
        XCTAssertNotNil(vm.approximateFacePreview)
        XCTAssertNotNil(vm.approximateFaceResult)
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == vm.toolContext?.preview?.id })

        vm.endToolDrag()
        waitUntil("release settles") { !vm.isSettlingFaceDrag }
        XCTAssertNil(vm.approximateFacePreview)
        XCTAssertNil(vm.approximateFaceResult)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == vm.toolContext?.preview?.id })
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

    func testSubtractiveDragShowsMeshResultWithOldBodyGhost() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(-2)
        let approx = try XCTUnwrap(vm.approximateFacePreview)
        XCTAssertEqual(approx.isAdditive, false)
        XCTAssertEqual(approx.distance, -2)

        // Until the first result lands the source shows unchanged, no slab.
        if vm.approximateFaceResult == nil {
            let before = vm.scene.bodies.filter { !$0.isGhost && !$0.isTranslucent }
            XCTAssertEqual(before.map(\.id), [body.id])
        }
        waitUntil("mesh result lands") { vm.approximateFaceResult?.distance == -2 }

        // The result stands in for the source in its own look, and the old
        // body is the one ghost - never a red or green tint.
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == body.id })
        let solids = vm.scene.bodies.filter { !$0.isGhost && !$0.isTranslucent }
        XCTAssertEqual(solids.count, 1)
        let result = try XCTUnwrap(solids.first)
        XCTAssertGreaterThan(result.renderMesh.triangleCount, 0)
        XCTAssertEqual(result.selectionState, SelectionStateNone.rawValue)
        XCTAssertGreaterThan(result.edges?.segmentCount ?? 0, 0)
        let ghosts = vm.scene.bodies.filter { $0.isGhost }
        XCTAssertEqual(ghosts.count, 1)
        let ghost = try XCTUnwrap(ghosts.first)
        XCTAssertNotEqual(ghost.id, result.id)
        XCTAssertTrue(ghost.isTranslucent)
        XCTAssertEqual(ghost.renderMesh.triangleCount, body.render.triangleCount)
        XCTAssertEqual(ghost.edges?.segmentCount, body.edges.segmentCount)
        // The cut: material went (the cap's extent is checked on a plain
        // block in `ApproximateMeshResultTests`).
        XCTAssertLessThan(meshVolume(result.renderMesh), meshVolume(body.render) - 1)
    }

    func testSignFlipNeverDrawsTheOldSignsResult() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(-2)
        waitUntil("cut result lands") { vm.approximateFaceResult?.distance == -2 }
        let cutVolume = meshVolume(try XCTUnwrap(vm.approximateFaceResult).mesh)

        // Crossing zero: until the +2 result lands the source shows
        // unchanged, never the cut result (as a ghost or solid).
        vm.setExtrudeDistance(2)
        XCTAssertEqual(vm.approximateFacePreview?.isAdditive, true)
        // Results land asynchronously, so the cut one is still the latest.
        XCTAssertEqual(vm.approximateFaceResult?.distance, -2)
        XCTAssertFalse(vm.scene.bodies.contains {
            $0.id != body.id && abs(meshVolume($0.renderMesh) - cutVolume) < 1e-3
        }, "the cut result must not show for a growing drag")
        let source = try XCTUnwrap(vm.scene.bodies.first { $0.id == body.id })
        XCTAssertFalse(source.isGhost)
        XCTAssertTrue(vm.scene.bodies.filter { $0.isGhost }.isEmpty)
        waitUntil("grow result lands") { vm.approximateFaceResult?.distance == 2 }
        try assertGrowResultIsGhostOverUntouchedSource(vm, body)
    }

    func testFacePrismGrowDrawsResultAsGhostOverUntouchedSource() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        XCTAssertEqual(vm.approximateFacePreview?.isAdditive, true)
        waitUntil("mesh result lands") { vm.approximateFaceResult?.distance == 2 }
        try assertGrowResultIsGhostOverUntouchedSource(vm, body)
    }

    func testPushPullGrowDrawsResultAsGhostOverUntouchedSource() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: true)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        XCTAssertEqual(vm.approximateFacePreview?.isAdditive, true)
        waitUntil("mesh result lands") { vm.approximateFaceResult?.distance == 2 }
        try assertGrowResultIsGhostOverUntouchedSource(vm, body)
    }

    /// The exact preview draws a grown push/pull result as the ghost over the
    /// untouched body; the drag does the same with the mesh result.
    private func assertGrowResultIsGhostOverUntouchedSource(_ vm: EditorViewModel, _ body: Body) throws {
        let source = try XCTUnwrap(vm.scene.bodies.first { $0.id == body.id })
        XCTAssertEqual(source.selectionState, SelectionStateNone.rawValue)
        XCTAssertFalse(source.isGhost)
        XCTAssertEqual(source.edges?.segmentCount, body.edges.segmentCount)
        let ghosts = vm.scene.bodies.filter { $0.isGhost }
        XCTAssertEqual(ghosts.count, 1)
        let result = try XCTUnwrap(ghosts.first)
        XCTAssertNotEqual(result.id, source.id)
        XCTAssertTrue(result.isTranslucent)
        XCTAssertNil(result.material)
        XCTAssertGreaterThan(result.renderMesh.triangleCount, 0)
        XCTAssertGreaterThan(result.edges?.segmentCount ?? 0, 0)
        XCTAssertGreaterThan(meshVolume(result.renderMesh), meshVolume(body.render) + 1)
    }

    func testOffsetFaceGrowDrawsResultAsGhostOverUntouchedSource() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        XCTAssertEqual(vm.approximateFacePreview?.isAdditive, true)
        waitUntil("mesh result lands") { vm.approximateFaceResult?.distance == 2 }
        try assertGrowResultIsGhostOverUntouchedSource(vm, body)
    }

    func testOffsetFaceApproximateDragHighlightsTheOriginalFaceOnly() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        EditorViewModel.approxPauseDelay = 10
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(-2)
        XCTAssertNotNil(vm.approximateFacePreview)
        waitUntil("mesh result lands") { vm.approximateFaceResult?.distance == -2 }

        let fill = try XCTUnwrap(vm.scene.profileFills.first {
            $0.color == SIMD4<Float>(0.50, 0.74, 1.0, 0.62)
        })
        XCTAssertFalse(fill.triangles.isEmpty)
        XCTAssertEqual(fill.triangles.count % 3, 0)
        // The blue stays on the original cap (z = 17), never moved with the result.
        for p in fill.triangles {
            XCTAssertEqual(Double(p.z), 17, accuracy: 1e-3)
        }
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

    func testFacePrismPauseBuildsOnceAndKeepsMeshResultMidDrag() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body, pushPull: false)
        vm.setFaceExtrudes(true)
        EditorViewModel.approxPauseDelay = 0.05
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()

        vm.setExtrudeDistance(2)
        XCTAssertNotNil(vm.approximateFacePreview)
        waitUntil("pause exact prism preview lands") {
            vm.toolContext?.lastBuiltDistance == 2 && vm.approximateFaceResult != nil
        }
        XCTAssertNotNil(vm.approximateFacePreview)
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
            vm.toolContext?.lastBuiltDistance == 2 && vm.approximateFaceResult != nil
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
