//
//  OffsetFaceVersusExtrudeTests.swift
//  modlr3dTests
//
//  The armrest lid's rim strip ends in a 6.3 mm² flat cap with a round along
//  its bottom edge (report 2026-12-09):
//  - Offset Face moves that cap along its normal and the round goes with it.
//    BRepOffset instead followed the tangent rounds over the whole part and
//    offset every face by the distance;
//  - the bar's Extrude switch adds or cuts the cap's own prism (the round
//    stays), instead of moving the face like Offset Face.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class OffsetFaceVersusExtrudeTests: XCTestCase {

    private static var retained: [AnyObject] = []
    private static let plateURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/STEP/armrest-base-plate.step")

    private func plate() throws -> Body {
        let handle = try XCTUnwrap(OCCTKernel.readSTEP(from: Self.plateURL).first)
        return try XCTUnwrap(STEPKit.body(from: handle, name: "plate", revision: 1))
    }

    /// The strip's end cap at z = 17, facing −z.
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

    func testOffsetOfTheEndCapMovesOnlyTheCapAndItsRound() throws {
        let body = try plate()
        let brep = try XCTUnwrap(body.brep)
        let cap = try endCap(of: body)
        let before = OCCTKernel.volume(brep)
        let point = KernelOps.faceCentroidPoint(cap)
        let tolerance = OCCTKernel.matchTolerance(for: brep)
        // What BRepOffset alone does: every face moves, the body grows on
        // all sides — the check must turn that down.
        if case let .success(raw) = OCCTKernel.offsetFacesResult(
            brep, at: [point], distance: 2, tolerance: tolerance) {
            XCTAssertFalse(OCCTKernel.offsetMovedOnlyTheFace(
                before: brep, after: raw, face: cap, render: body.render, distance: 2))
        }
        let pushed = try OCCTKernel.pushPullResult(
            brep, face: cap, render: body.render, distance: 2).get()
        let expected = OCCTKernel.volume(pushed) - before
        // Past ~2 mm BRepOffset throws on this part; the cap still moves
        // (report 2026-12-09: "only works for about 2mm").
        for d in [2.0, -2.0, 6.0, -6.0, 15.0] {
            let moved = try OCCTKernel.checkedOffsetFacesResultWithAncestry(
                brep, at: [point], distance: d, tolerance: tolerance,
                flat: cap, render: body.render).get().handle
            XCTAssertTrue(OCCTKernel.healthReport(for: moved).isValid)
            XCTAssertEqual(OCCTKernel.volume(moved) - before, expected * d / 2,
                           accuracy: 0.05 * abs(d), "cap + its round, \(d) mm")
            XCTAssertEqual(OCCTKernel.bounds(moved)?.max.x ?? 0,
                           OCCTKernel.bounds(brep)?.max.x ?? 1, accuracy: 1e-6,
                           "the rest of the body did not move")
        }
    }

    private func editor() throws -> (EditorViewModel, Body) {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Offset vs Extrude")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        vm.importSTEP(data: try Data(contentsOf: Self.plateURL), fileName: "plate.step")
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        return (vm, body)
    }

    /// Tap the cap from in front of it: the tool opens on Offset Face.
    private func tapCap(_ vm: EditorViewModel, _ body: Body) throws {
        let c = KernelOps.faceCentroidPoint(try endCap(of: body))
        let target = SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
        vm.mode = .idle
        vm.handle(.tap(ray: Ray(origin: target + SIMD3(0, 0, -40), direction: SIMD3(0, 0, 1))))
        guard case .faceSelected = vm.mode else { return XCTFail("got \(vm.mode)") }
    }

    func testTappedCapOffsetsWithoutGrowingTheWholeBody() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        XCTAssertEqual(vm.toolOutline?.offsetFace, true)
        vm.setExtrudeDistance(2)
        vm.commitTool()
        let after = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id }?.brep)
        let added = OCCTKernel.volume(after) - before
        XCTAssertGreaterThan(added, 6.29 * 2, "the cap's prism and more: the round came along")
        XCTAssertLessThan(added, 6.29 * 2 * 1.5, "not the whole body offset")
    }

    func testExtrudeSwitchCutsTheCapsPrismAndPreviewsTheCutBody() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        vm.setExtrudeDistance(-2)
        let context = try XCTUnwrap(vm.toolContext)
        // preview: the cut body, the old shape ghosted behind it.
        XCTAssertTrue(context.previewReplacesSource, "the result replaces the body")
        let shown = try XCTUnwrap(context.preview?.brep)
        XCTAssertEqual(before - OCCTKernel.volume(shown), 6.29 * 2, accuracy: 0.2,
                       "the preview is what the commit keeps")
        let box = try XCTUnwrap(context.prismTool?.render.localAABB)
        XCTAssertEqual(Double(box.max.z - box.min.z), 2, accuracy: 0.01, "the cap's 2 mm prism")
        vm.commitTool()
        let after = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id }?.brep)
        let removed = before - OCCTKernel.volume(after)
        XCTAssertEqual(removed, before - OCCTKernel.volume(shown), accuracy: 1e-3)
        XCTAssertEqual(removed, 6.29 * 2, accuracy: 0.2, "only the prism: the round stays")
    }

    func testExtrudeSwitchDragBuildsTheCutBodyInTheBackground() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        let c = KernelOps.faceCentroidPoint(try endCap(of: body))
        XCTAssertTrue(vm.beginToolDrag(ray: Ray(
            origin: SIMD3(Float(c.x) - 40, Float(c.y), Float(c.z)), direction: SIMD3(1, 0, 0))))
        EditorViewModel.FacePreviewDebug.reset()
        vm.setExtrudeDistance(-1)
        // The Boolean lands from the background job, not on this call.
        let landed = expectation(description: "the cut body lands")
        func poll() {
            if let shown = vm.toolContext?.preview?.brep, vm.toolContext?.previewReplacesSource == true,
               abs(before - OCCTKernel.volume(shown) - 6.29) < 0.2 {
                landed.fulfill()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }
        poll()
        wait(for: [landed], timeout: 10)
        vm.setExtrudeDistance(-2)
        vm.endToolDrag()
        XCTAssertTrue(vm.isSettlingFaceDrag, "the release settles in the background")
        waitUntil("the settled cut lands") {
            !vm.isSettlingFaceDrag && vm.toolContext?.lastBuiltDistance == -2
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0, "no kernel build on main")
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertEqual(before - OCCTKernel.volume(shown), 6.29 * 2, accuracy: 0.2,
                       "letting go settles the value in the background")
    }

    /// The slot's back wall under the boss (8 × 1.9 mm, z = 5, facing −z),
    /// with an R0.6 round along its bottom edge whose ends meet the slot's
    /// side rounds, so the round cannot be re-made on its own (2026-12-10).
    private func slotWall(of body: Body) throws -> PlanarFace {
        let mesh = body.render
        var seen = Set<Int>()
        for t in 0..<mesh.triangleCount where !seen.contains(t) {
            guard let face = FaceTopology.planarFace(in: mesh, seedTriangle: t) else {
                seen.insert(t)
                continue
            }
            seen.formUnion(face.triangles)
            let c = KernelOps.faceCentroidPoint(face)
            if face.normal.z < -0.99, abs(c.z - 5) < 0.01,
               abs(MeasureKit.faceArea(mesh, triangles: face.triangles) - 15.34) < 0.05 { return face }
        }
        throw XCTSkip("no slot wall at z = 5")
    }

    func testOffsetOfTheSlotWallTakesItsRoundAlong() throws {
        let body = try plate()
        let brep = try XCTUnwrap(body.brep)
        let wall = try slotWall(of: body)
        let before = OCCTKernel.volume(brep)
        let roundsBefore = OCCTKernel.faceTypeCounts(brep).cylindrical
        for d in [-2.4, -7.0, 2.0] {
            let moved = try OCCTKernel.checkedOffsetFacesResultWithAncestry(
                brep, at: [KernelOps.faceCentroidPoint(wall)], distance: d,
                tolerance: OCCTKernel.matchTolerance(for: brep),
                flat: wall, render: body.render).get().handle
            XCTAssertTrue(OCCTKernel.healthReport(for: moved).isValid)
            // The whole 8 × 2.5 mm end moves, round included — not only the
            // 8 × 1.9 mm flat (15.2 mm³ per mm, the round left behind).
            XCTAssertEqual(OCCTKernel.volume(moved) - before, 20 * d, accuracy: 0.05, "\(d) mm")
            XCTAssertEqual(OCCTKernel.faceTypeCounts(moved).cylindrical, roundsBefore, "the round is still there")
        }
    }

    // MARK: Release and commit never wait on the main actor (2026-12-10 freezes)

    private func capDragRay(_ body: Body) throws -> Ray {
        let c = KernelOps.faceCentroidPoint(try endCap(of: body))
        return Ray(origin: SIMD3(Float(c.x) - 40, Float(c.y), Float(c.z)), direction: SIMD3(1, 0, 0))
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

    func testCommitReusesThePreviewBuiltAtTheSameDistance() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        vm.setExtrudeDistance(2)
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        EditorViewModel.FacePreviewDebug.reset()
        vm.commitTool()
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 0, "no second kernel offset")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown, "the preview's own B-rep is kept")
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(committed.brep)), OCCTKernel.volume(shown),
                       accuracy: 1e-9)
        XCTAssertGreaterThan(OCCTKernel.volume(shown), before)
        XCTAssertNil(vm.toolContext)
    }

    func testReleaseAfterABackgroundDragNeverBuildsOnTheMainActor() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        vm.setExtrudeDistance(1)
        vm.setExtrudeDistance(2)
        vm.endToolDrag()
        XCTAssertTrue(vm.isSettlingFaceDrag, "the value let go at is still in the background")
        waitUntil("the settled preview lands") {
            !vm.isSettlingFaceDrag && vm.toolContext?.lastBuiltDistance == 2
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0, "no kernel offset on the main actor")
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertGreaterThan(OCCTKernel.volume(shown), before)
        XCTAssertEqual(vm.toolContext?.isPendingValid, true)
    }

    func testPastTheLimitReleaseSnapsBackAfterTheSettle() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body)
        let ray = try capDragRay(body)
        XCTAssertTrue(vm.beginToolDrag(ray: ray))
        vm.setExtrudeDistance(2)
        vm.endToolDrag()
        waitUntil("first settle") { !vm.isSettlingFaceDrag && vm.toolContext?.lastBuiltDistance == 2 }
        let held = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertTrue(vm.beginToolDrag(ray: ray))
        EditorViewModel.FacePreviewDebug.reset()
        vm.setExtrudeDistance(-1000)
        vm.endToolDrag()
        waitUntil("snap back") {
            !vm.isSettlingFaceDrag && (vm.toolContext?.distance ?? 0) == 2
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        XCTAssertEqual(vm.toolContext?.isPendingValid, true)
        XCTAssertTrue(vm.toolContext?.preview?.brep === held, "the held result, not a rebuild")
        XCTAssertNil(vm.offsetFaceRefusal)
    }

    func testCommitDuringTheSettleWaitsForItsResultAndCanBeCancelled() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        vm.endToolDrag()
        vm.commitTool()
        XCTAssertTrue(vm.isComputingFaceCommit, "the card shows, nothing blocks")
        vm.commitTool() // ignored while waiting
        vm.cancelFaceCommit()
        XCTAssertFalse(vm.isComputingFaceCommit)
        XCTAssertNotNil(vm.toolContext, "Cancel keeps the tool armed")
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.session.document.bodies.first?.brep)),
                       before, accuracy: 1e-9)
        waitUntil("settle") { !vm.isSettlingFaceDrag && vm.toolContext?.lastBuiltDistance == 2 }
        // Again, left to finish: the commit completes from the landed result.
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(3)
        vm.endToolDrag()
        vm.commitTool()
        waitUntil("committed") { vm.toolContext == nil }
        XCTAssertFalse(vm.isComputingFaceCommit)
        XCTAssertGreaterThan(OCCTKernel.volume(try XCTUnwrap(
            vm.session.document.bodies.first { $0.id == body.id }?.brep)), before)
    }

    // MARK: Review findings (2026-12-10): nothing waits for an abandoned build

    override func tearDown() {
        #if DEBUG
        EditorViewModel.FacePreviewDebug.reset()
        #endif
        super.tearDown()
    }

    private func bodyVolume(_ vm: EditorViewModel, _ id: BodyID) throws -> Double {
        OCCTKernel.volume(try XCTUnwrap(vm.session.document.bodies.first { $0.id == id }?.brep))
    }

    func testClosingTheToolAfterCancellingACommitBuildNeverWaitsForIt() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        vm.setExtrudeDistance(2)
        // No reusable preview: the commit builds off the main actor, slowly.
        vm.toolContext?.previewSourceRevision = nil
        EditorViewModel.FacePreviewDebug.reset()
        EditorViewModel.FacePreviewDebug.commitBuildDelay = 3
        vm.commitTool()
        XCTAssertTrue(vm.isComputingFaceCommit)
        waitUntil("the build has its private copy") { EditorViewModel.FacePreviewDebug.counts.all >= 1 }
        vm.cancelFaceCommit()
        let started = Date()
        vm.cancelTool()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5,
                          "the close does not wait for the abandoned build")
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
    }

    // MARK: Offset Face previews run on a private copy: nothing waits for them

    #if DEBUG
    /// A drag with a slow preview in flight: the job has its copy and sleeps.
    private func slowDrag(_ vm: EditorViewModel, _ body: Body) throws {
        try tapCap(vm, body)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        EditorViewModel.FacePreviewDebug.previewBuildDelay = 1
        vm.setExtrudeDistance(2)
        waitUntil("the job has its copy") { EditorViewModel.FacePreviewDebug.previewCopies >= 1 }
    }

    /// The abandoned slow job finishes before the test ends, so its build
    /// cannot land in the next test's counters.
    private func waitForAbandonedPreviews() {
        waitUntil("abandoned previews finish") {
            EditorViewModel.FacePreviewDebug.previewJobsInFlight == 0
        }
    }

    func testCancelToolNeverWaitsForASlowPreview() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try slowDrag(vm, body)
        let started = Date()
        vm.cancelTool()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
        waitForAbandonedPreviews()
    }

    func testUndoAndRedoNeverWaitForASlowPreview() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body)
        vm.setExtrudeDistance(2)
        vm.commitTool()
        waitUntil("committed") { vm.toolContext == nil }
        vm.undo()
        let reopened = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        try slowDrag(vm, reopened)
        var started = Date()
        vm.redo()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5, "redo")
        try slowDrag(vm, try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id }))
        started = Date()
        vm.undo()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5, "undo")
        waitForAbandonedPreviews()
    }

    func testTypedValueNeverWaitsForASlowPreview() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try slowDrag(vm, body)
        let started = Date()
        XCTAssertTrue(vm.setOffsetFaceDisplayValue(3))
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        EditorViewModel.FacePreviewDebug.previewBuildDelay = 0
        waitUntil("3 mm lands", timeout: 30) {
            !vm.isSettlingFaceDrag && vm.toolContext?.lastBuiltDistance == 3
        }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        XCTAssertGreaterThan(OCCTKernel.volume(try XCTUnwrap(vm.toolContext?.preview?.brep)), before)
    }

    func testTypedThenCommitCompletesFromTheBackgroundJob() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        EditorViewModel.FacePreviewDebug.reset()
        XCTAssertTrue(vm.setOffsetFaceDisplayValue(3))
        vm.commitTool()
        waitUntil("the commit completes", timeout: 30) { vm.toolContext == nil }
        XCTAssertGreaterThan(try bodyVolume(vm, body.id), before)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
    }

    func testTheSourceIsCopiedOnceAcrossDragFramesAndCommitStillReuses() throws {
        let (vm, body) = try editor()
        try tapCap(vm, body)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        for d in [1.0, 1.5, 2.0] {
            vm.setExtrudeDistance(d)
            waitUntil("\(d) lands") { vm.toolContext?.lastBuiltDistance == d }
        }
        vm.endToolDrag()
        waitUntil("settled") { !vm.isSettlingFaceDrag }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.previewCopies, 1)
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        let kernelBuilds = EditorViewModel.FacePreviewDebug.counts.all
        vm.commitTool()
        waitUntil("committed") { vm.toolContext == nil }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, kernelBuilds, "no extra build")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown)
    }

    func testTypedRefusalEndsRedWithoutSnapBackAndCommitReportsAtOnce() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        XCTAssertTrue(vm.setOffsetFaceDisplayValue(-1000))
        waitUntil("the refusal lands") {
            !vm.isSettlingFaceDrag && vm.toolContext?.offsetFaceRefused != nil
        }
        XCTAssertEqual(vm.toolContext?.isPendingValid, false)
        XCTAssertEqual(vm.toolContext?.distance ?? 0, -1000, accuracy: 1e-6, "no snap-back")
        vm.commitTool()
        XCTAssertFalse(vm.isComputingFaceCommit, "reported at once")
        XCTAssertTrue(vm.errorMessage?.hasPrefix("The face could not be offset") == true)
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
    }
    #endif

    func testCommitByReuseWhileAnOlderJobRunsWaitsForTheQueueThenReusesThePreview() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        waitUntil("2 mm lands") { vm.toolContext?.lastBuiltDistance == 2 }
        vm.endToolDrag()
        waitUntil("2 mm settles") { !vm.isSettlingFaceDrag }
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        #if DEBUG
        defer {
            EditorViewModel.approxPauseDelay = 0.2
            EditorViewModel.FacePreviewDebug.previewBuildDelay = 0
        }
        EditorViewModel.approxPauseDelay = 0.05
        EditorViewModel.FacePreviewDebug.previewBuildDelay = 0.3
        #endif
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        vm.setExtrudeDistance(5)   // pause fires and starts the 5 mm kernel job
        #if DEBUG
        waitUntil("the 5 mm job is running") { EditorViewModel.FacePreviewDebug.previewJobsInFlight > 0 }
        EditorViewModel.FacePreviewDebug.previewBuildDelay = 0
        #endif
        vm.setExtrudeDistance(2)   // back; the 2 mm result is still the one shown
        vm.commitTool()
        XCTAssertTrue(vm.isComputingFaceCommit, "the card shows while the older job runs")
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9, "document untouched until idle")
        waitUntil("the commit completes") { vm.toolContext == nil }
        XCTAssertFalse(vm.isComputingFaceCommit)
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown, "the 2 mm preview's own B-rep")
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 1, "only the older 5 mm job, no further build")
    }

    func testCommitTappedDuringARefusedSettleReportsTheRefusalAndStaysArmed() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(2)
        waitUntil("2 mm lands") { vm.toolContext?.lastBuiltDistance == 2 }
        vm.setExtrudeDistance(-1000)
        vm.endToolDrag()
        XCTAssertTrue(vm.isSettlingFaceDrag)
        vm.commitTool()
        XCTAssertTrue(vm.isComputingFaceCommit)
        waitUntil("settled") { !vm.isComputingFaceCommit && !vm.isSettlingFaceDrag }
        XCTAssertNotNil(vm.toolContext, "the tool stays armed")
        XCTAssertTrue(vm.errorMessage?.hasPrefix("The face could not be offset") == true,
                      "\(vm.errorMessage ?? "nil")")
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9, "no commit at the earlier distance")
        XCTAssertEqual(vm.toolContext?.distance ?? 0, 2, accuracy: 1e-6, "the arrow still snaps back")
    }

    func testCommitAtADistanceThePreviewRefusedReportsAtOnceWithoutTheKernel() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        vm.setExtrudeDistance(-1000)
        XCTAssertNotNil(vm.offsetFaceRefusal)
        EditorViewModel.FacePreviewDebug.reset()
        vm.commitTool()
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 0, "no kernel run")
        XCTAssertFalse(vm.isComputingFaceCommit)
        XCTAssertTrue(vm.errorMessage?.hasPrefix("The face could not be offset") == true)
        XCTAssertNotNil(vm.toolContext)
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
    }

    // MARK: Face-Prism Extrude background drag, reuse, and detached commit

    #if DEBUG
    func testFacePrismCommitReusesPreviewWithoutSecondKernelBuild() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        vm.setExtrudeDistance(-2)
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        EditorViewModel.FacePreviewDebug.reset()
        vm.commitTool()
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 0, "no second kernel boolean")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown, "the preview's own B-rep is kept")
        XCTAssertEqual(before - OCCTKernel.volume(try XCTUnwrap(committed.brep)),
                       6.29 * 2, accuracy: 0.2)
        XCTAssertNil(vm.toolContext)
    }

    func testFacePrismReleaseNeverBuildsOnMainAndCopiesSourceOnce() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        for d in [-1.0, -1.5, -2.0] {
            vm.setExtrudeDistance(d)
            waitUntil("\(d) lands") { vm.toolContext?.lastBuiltDistance == d }
        }
        vm.endToolDrag()
        waitUntil("settled") { !vm.isSettlingFaceDrag }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.previewCopies, 1)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        let kernelBuilds = EditorViewModel.FacePreviewDebug.counts.all
        vm.commitTool()
        waitUntil("committed") { vm.toolContext == nil }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, kernelBuilds, "reused on commit")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown)
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
    }

    func testFacePrismCommitDuringSettleWaitsAndCanBeCancelled() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        vm.setExtrudeDistance(-2)
        vm.endToolDrag()
        vm.commitTool()
        XCTAssertTrue(vm.isComputingFaceCommit, "the card shows, nothing blocks")
        vm.cancelFaceCommit()
        XCTAssertFalse(vm.isComputingFaceCommit)
        XCTAssertNotNil(vm.toolContext, "Cancel keeps the tool armed")
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
        waitUntil("settle") { !vm.isSettlingFaceDrag && vm.toolContext?.lastBuiltDistance == -2 }
        vm.commitTool()
        waitUntil("committed") { vm.toolContext == nil }
        XCTAssertFalse(vm.isComputingFaceCommit)
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
    }

    func testFacePrismClosingAfterCancellingCommitBuildNeverWaits() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        vm.setExtrudeDistance(-2)
        vm.toolContext?.previewSourceRevision = nil
        EditorViewModel.FacePreviewDebug.reset()
        EditorViewModel.FacePreviewDebug.commitBuildDelay = 2
        vm.commitTool()
        XCTAssertTrue(vm.isComputingFaceCommit)
        waitUntil("the build has its private copy") { EditorViewModel.FacePreviewDebug.counts.all >= 1 }
        vm.cancelFaceCommit()
        let started = Date()
        vm.cancelTool()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
    }

    func testFacePrismKnownSubtractRefusalReportsAtOnceWithoutKernel() throws {
        let (vm, _) = try editor()
        let placement = Transform3D(translation: SIMD3(1000, 0, 0))
        let boxBrep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        var box = try XCTUnwrap(STEPKit.body(from: boxBrep, name: "Box", revision: 1))
        box.transform = placement
        vm.session.perform(AddBodyCommand(body: box))
        let before = try bodyVolume(vm, box.id)
        vm.mode = .idle
        vm.handle(.tap(ray: Ray(origin: SIMD3(1000, 30, 0), direction: SIMD3(0, -1, 0))))
        guard case .faceSelected = vm.mode else { return XCTFail("got \(vm.mode)") }
        vm.setFaceExtrudes(true)
        vm.setExtrudeDistance(-100)
        XCTAssertNotNil(vm.toolContext?.facePrismRefused)
        EditorViewModel.FacePreviewDebug.reset()
        vm.commitTool()
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 0, "no kernel run")
        XCTAssertFalse(vm.isComputingFaceCommit)
        XCTAssertTrue(vm.errorMessage?.hasPrefix("The cut in") == true,
                      "\(vm.errorMessage ?? "nil")")
        XCTAssertNotNil(vm.toolContext)
        XCTAssertEqual(try bodyVolume(vm, box.id), before, accuracy: 1e-9)
    }

    func testFaceOptionEditsAreIgnoredDuringInFlightCommit() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        vm.setExtrudeDistance(-2)
        vm.toolContext?.previewSourceRevision = nil
        EditorViewModel.FacePreviewDebug.reset()
        EditorViewModel.FacePreviewDebug.commitBuildDelay = 0.25
        defer { EditorViewModel.FacePreviewDebug.reset() }
        vm.commitTool()
        XCTAssertTrue(vm.isComputingFaceCommit)
        vm.setExtrudeSymmetric(true)
        vm.setBooleanOverride(.newBody)
        vm.setFaceExtrudes(false)
        let context = try XCTUnwrap(vm.toolContext)
        XCTAssertFalse(context.symmetric)
        XCTAssertEqual(context.booleanOverride, .auto)
        XCTAssertTrue(context.faceExtrudes)
        waitUntil("commit completes") { !vm.isComputingFaceCommit && vm.toolContext == nil }
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 1)
    }

    // MARK: Analytic Planar Push/Pull background drag, reuse, and detached commit

    private func tapCapForPlanarPushPull(_ vm: EditorViewModel, _ body: Body) throws {
        try tapCap(vm, body)
        vm.toolContext?.offsetTargets = []
    }

    func testPlanarPushPullCommitReusesPreviewWithoutSecondKernelBuild() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCapForPlanarPushPull(vm, body)
        vm.setExtrudeDistance(2)
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        EditorViewModel.FacePreviewDebug.reset()
        vm.commitTool()
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, 0, "no second kernel push/pull")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown, "the preview's own B-rep is kept")
        XCTAssertGreaterThan(try bodyVolume(vm, body.id), before)
        XCTAssertNil(vm.toolContext)
    }

    func testPlanarPushPullReleaseNeverBuildsOnMainAndCopiesSourceOnce() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCapForPlanarPushPull(vm, body)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.reset()
        for d in [1.0, 1.5, 2.0] {
            vm.setExtrudeDistance(d)
            waitUntil("\(d) lands") { vm.toolContext?.lastBuiltDistance == d }
        }
        vm.endToolDrag()
        waitUntil("settled") { !vm.isSettlingFaceDrag }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.previewCopies, 1)
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.main, 0)
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        let kernelBuilds = EditorViewModel.FacePreviewDebug.counts.all
        vm.commitTool()
        waitUntil("committed") { vm.toolContext == nil }
        XCTAssertEqual(EditorViewModel.FacePreviewDebug.counts.all, kernelBuilds, "reused on commit")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown)
        XCTAssertGreaterThan(try bodyVolume(vm, body.id), before)
    }

    func testPlanarPushPullCommitDuringSettleWaitsAndCanBeCancelled() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCapForPlanarPushPull(vm, body)
        XCTAssertTrue(vm.beginToolDrag(ray: try capDragRay(body)))
        EditorViewModel.FacePreviewDebug.previewBuildDelay = 0.2
        vm.setExtrudeDistance(2)
        vm.endToolDrag()
        vm.commitTool()
        EditorViewModel.FacePreviewDebug.previewBuildDelay = 0
        XCTAssertTrue(vm.isComputingFaceCommit, "the card shows, nothing blocks")
        vm.cancelFaceCommit()
        XCTAssertFalse(vm.isComputingFaceCommit)
        XCTAssertNotNil(vm.toolContext, "Cancel keeps the tool armed")
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
        waitUntil("settle") { !vm.isSettlingFaceDrag && vm.toolContext?.lastBuiltDistance == 2 }
        vm.commitTool()
        waitUntil("committed") { vm.toolContext == nil }
        XCTAssertFalse(vm.isComputingFaceCommit)
        XCTAssertGreaterThan(try bodyVolume(vm, body.id), before)
    }

    func testPlanarPushPullClosingAfterCancellingCommitBuildNeverWaits() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try tapCapForPlanarPushPull(vm, body)
        vm.setExtrudeDistance(2)
        vm.toolContext?.previewSourceRevision = nil
        EditorViewModel.FacePreviewDebug.reset()
        EditorViewModel.FacePreviewDebug.commitBuildDelay = 2
        vm.commitTool()
        XCTAssertTrue(vm.isComputingFaceCommit)
        waitUntil("the build has its private copy") { EditorViewModel.FacePreviewDebug.counts.all >= 1 }
        vm.cancelFaceCommit()
        let started = Date()
        vm.cancelTool()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
    }
    #endif
}
