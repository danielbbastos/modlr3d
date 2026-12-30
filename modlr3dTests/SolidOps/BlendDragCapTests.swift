//
//  BlendDragCapTests.swift
//  modlr3dTests
//
//  The arrow stops at the largest chamfer the kernel can build, as it does
//  for fillets, instead of running into "too large for the local geometry".
//  `OCCTKernel.maxChamferDistance` must name a setback that builds, with a
//  slightly larger one refused.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

final class BlendDragCapTests: XCTestCase {

    /// A 30 × 12 × 30 block (y up); the top front edge runs along x at y 12.
    private func block() throws -> BRepHandle {
        try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 30, depth: 30, height: 12), placement: .identity))
    }

    private func topFrontEdgeMidpoint(_ brep: BRepHandle) throws -> SIMD3<Double> {
        let mids = OCCTKernel.edgeMidpoints(brep).values
        return try XCTUnwrap(mids.max { a, b in (a.y + a.z) < (b.y + b.z) })
    }

    func testTheChamferCapBuildsAndJustAboveItDoesNot() throws {
        let brep = try block()
        let mid = try topFrontEdgeMidpoint(brep)
        let tol = OCCTKernel.matchTolerance(for: brep)
        let cap = OCCTKernel.maxChamferDistance(brep, at: [mid], tolerance: tol)
        XCTAssertGreaterThan(cap, 1, "a 12 mm face takes a sizeable chamfer")
        XCTAssertLessThanOrEqual(cap, 12.001, "never past the face it eats into")
        if case .failure(let e) = OCCTKernel.chamferResult(brep, at: [mid], distance: cap, tolerance: tol) {
            XCTFail("the cap itself must build: \(e)")
        }
        if case .success = OCCTKernel.chamferResult(brep, at: [mid], distance: cap * 1.2 + 0.5, tolerance: tol) {
            XCTFail("well past the cap must not build")
        }
    }

    func testTheFilletCapStillWorks() throws {
        let brep = try block()
        let mid = try topFrontEdgeMidpoint(brep)
        let cap = OCCTKernel.maxFilletRadius(brep, at: [mid], tolerance: OCCTKernel.matchTolerance(for: brep))
        XCTAssertGreaterThan(cap, 1)
    }

    #if DEBUG
    func testPreviewValidationSkipAndEnsureValidPromotesHandle() throws {
        defer {
            OCCTKernel.debugSetSkipPreviewValidation(true)
            OCCTKernel.debugResetValidationCallCount()
        }

        let boxA = try OCCTKernel.ensureValid(try block()).get()
        let boxB = try OCCTKernel.ensureValid(try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 20), placement: .identity))).get()
        let mid = try topFrontEdgeMidpoint(boxA)
        let tol = OCCTKernel.matchTolerance(for: boxA)

        OCCTKernel.debugResetValidationCallCount()

        var filletHandle: BRepHandle!
        var boolHandle: BRepHandle!
        var offsetHandle: BRepHandle!

        try OCCTKernel.withPreviewValidationSkipped {
            filletHandle = try OCCTKernel.filletResult(boxA, at: [mid], radius: 2, tolerance: tol).get()
            boolHandle = try OCCTKernel.booleanResult(boxA, boxB, op: 0).get().handle
            offsetHandle = try OCCTKernel.offsetFacesResult(
                boxA, at: [SIMD3(0, 12, 0)], distance: 2, tolerance: tol).get()
        }

        // BRepOffset intentionally forces validation even in preview mode
        // (commit 51e60146) so invalid local-intersection solids trigger
        // full-intersection fallback; fillet and boolean still skip it.
        XCTAssertEqual(OCCTKernel.debugValidationCallCount, 1)
        XCTAssertFalse(OCCTKernel.isKnownValid(filletHandle))
        XCTAssertFalse(OCCTKernel.isKnownValid(boolHandle))
        XCTAssertTrue(OCCTKernel.isKnownValid(offsetHandle))

        let promoted = try OCCTKernel.ensureValid(filletHandle).get()
        XCTAssertTrue(promoted === filletHandle)
        XCTAssertTrue(OCCTKernel.isKnownValid(promoted))

        let countAfterFirst = OCCTKernel.debugValidationCallCount
        XCTAssertGreaterThan(countAfterFirst, 0)
        let promotedAgain = try OCCTKernel.ensureValid(promoted).get()
        XCTAssertTrue(promotedAgain === promoted)
        XCTAssertEqual(OCCTKernel.debugValidationCallCount, countAfterFirst)
    }

    func testMaxBlendSizeMinimizesValidationCalls() throws {
        defer { OCCTKernel.debugResetValidationCallCount() }

        let brep = try block()
        let mid = try topFrontEdgeMidpoint(brep)
        let tol = OCCTKernel.matchTolerance(for: brep)

        OCCTKernel.debugResetValidationCallCount()
        let filletCap = OCCTKernel.maxFilletRadius(brep, at: [mid], tolerance: tol)
        XCTAssertLessThanOrEqual(OCCTKernel.debugValidationCallCount, 2)
        XCTAssertGreaterThan(filletCap, 1)
        let filleted = try OCCTKernel.filletResult(brep, at: [mid], radius: filletCap, tolerance: tol).get()
        XCTAssertTrue(OCCTKernel.isKnownValid(filleted))

        OCCTKernel.debugResetValidationCallCount()
        let chamferCap = OCCTKernel.maxChamferDistance(brep, at: [mid], tolerance: tol)
        XCTAssertLessThanOrEqual(OCCTKernel.debugValidationCallCount, 2)
        XCTAssertGreaterThan(chamferCap, 1)
        let chamfered = try OCCTKernel.chamferResult(brep, at: [mid], distance: chamferCap, tolerance: tol).get()
        XCTAssertTrue(OCCTKernel.isKnownValid(chamfered))
    }
    #endif
}

#if DEBUG
@MainActor
final class BlendBackgroundTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    override func tearDown() {
        EditorViewModel.BlendPreviewDebug.reset()
        super.tearDown()
    }

    private func editor(featureOwned: Bool = false, height: Double = 12) throws -> (EditorViewModel, Body) {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Blend Background Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        if featureOwned {
            // A feature-owned block, so a blend on it records a feature.
            let node = FeatureNode(
                name: "Box",
                kind: .primitive(spec: .box(width: 30, depth: 30, height: 12), placement: .identity),
                outputBodyIDs: [BodyID()])
            vm.session.recordAndRebuild([node], title: "Box", mode: .inline)
            return (vm, try XCTUnwrap(vm.session.document.bodies.first))
        }
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 30, depth: 30, height: height), placement: .identity))
        let body = try XCTUnwrap(STEPKit.body(from: brep, name: "Block", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        return (vm, body)
    }

    private func pickTopFrontEdge(_ vm: EditorViewModel, body: Body, kind: BlendKind = .fillet) throws {
        vm.selection = [body.id]
        vm.beginBlend(kind)
        // Tap right beside the top-front edge (y = 12, z = 15) so that edge is nearest.
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 30, 14.9), direction: SIMD3(0, -1, 0))))
        XCTAssertFalse(vm.blendSelectedEdges.isEmpty, "edge must be selected")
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

    private func bodyVolume(_ vm: EditorViewModel, _ id: BodyID) throws -> Double {
        OCCTKernel.volume(try XCTUnwrap(vm.session.document.bodies.first { $0.id == id }?.brep))
    }

    func testBeginBlendDragComputesCapOffMainThread() throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        EditorViewModel.BlendPreviewDebug.reset()
        XCTAssertTrue(vm.beginBlendDrag())
        XCTAssertNil(vm.blendDragMax, "cap is not computed synchronously on main")
        waitUntil("cap arrives off-main") { vm.blendDragMax != nil }
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.capQueriesOnMain, 0)
        XCTAssertGreaterThan(vm.blendDragMax ?? 0, 1)
        vm.endBlendDrag()
        waitUntil("settled") { !vm.isSettlingBlendDrag }
    }

    func testBlendReleaseAfterBackgroundDragNeverBuildsOnMainAndCopiesSourceOnce() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()
        for r in [1.2, 1.5, 2.0] {
            let prevBuilds = EditorViewModel.BlendPreviewDebug.counts.all
            vm.blendValue = r
            waitUntil("\(r) lands") {
                EditorViewModel.BlendPreviewDebug.counts.all > prevBuilds
                    && EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
                    && vm.blendPreview != nil
            }
        }
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0.15
        vm.blendValue = 2.5
        vm.endBlendDrag()
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0
        XCTAssertTrue(vm.isSettlingBlendDrag, "release settles in the background")
        waitUntil("settled") { !vm.isSettlingBlendDrag && vm.blendValue == 2.5 }
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.main, 0)
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.previewCopies, 1)
        let shown = try XCTUnwrap(vm.blendPreview?.brep)
        let builds = EditorViewModel.BlendPreviewDebug.counts.all
        vm.commitBlend()
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, builds, "reused on commit")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown)
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
    }

    func testBlendCommitReusesPreviewWithoutSecondKernelBuild() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .chamfer)
        vm.blendValue = 2.0
        let shown = try XCTUnwrap(vm.blendPreview?.brep)
        EditorViewModel.BlendPreviewDebug.reset()
        vm.commitBlend()
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0, "no second kernel blend")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === shown, "the preview's own B-rep is kept")
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
        if case .pickingBlendEdges = vm.mode { XCTFail("blend must close after commit") }
    }

    /// The size rides the arrow as a pill, and typing in it applies the blend.
    func testTypedSizeInTheArrowPillAppliesTheBlend() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        vm.selection = [body.id]
        vm.beginBlend(.chamfer)
        XCTAssertNil(vm.extrudeArrowLabel, "no edge, no arrow, no pill")
        try pickTopFrontEdge(vm, body: body, kind: .chamfer)
        vm.blendValue = 2
        XCTAssertEqual(vm.extrudeArrowLabel?.text, AppSettings.shared.unit.compactLengthString(fromMM: 2))
        vm.beginExtrudeArrowEdit()
        vm.commitExtrudeArrowEdit("nonsense")
        XCTAssertFalse(vm.editingExtrudeArrow)
        XCTAssertEqual(vm.blendValue, 2, "text that is no size changes nothing")
        vm.beginExtrudeArrowEdit()
        vm.commitExtrudeArrowEdit("\(AppSettings.shared.unit.display(fromMM: 3))")
        XCTAssertFalse(vm.editingExtrudeArrow)
        if case .pickingBlendEdges = vm.mode { XCTFail("the typed size must apply the blend") }
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
    }

    /// Left on, the next edge's arrow would open already being edited.
    func testTheArrowFieldGoesWithTheLastEdge() throws {
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body)
        vm.beginExtrudeArrowEdit()
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 30, 14.9), direction: SIMD3(0, -1, 0))))
        XCTAssertTrue(vm.blendSelectedEdges.isEmpty, "the same edge again takes it out")
        XCTAssertFalse(vm.editingExtrudeArrow)
        vm.cancelBlend()
    }

    func testZeroInTheArrowPillRemovesAReopenedBlendOnly() throws {
        let (vm, _) = try editor(featureOwned: true)
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        try pickTopFrontEdge(vm, body: body)
        vm.blendValue = 2
        vm.commitExtrudeArrowEdit("0")
        XCTAssertEqual(vm.blendValue, 2, "a new blend has no zero size")
        vm.commitBlend()
        let fillet = try XCTUnwrap(vm.session.document.features.nodes.last).id
        XCTAssertTrue(vm.beginBlendEdit(fillet))
        vm.commitExtrudeArrowEdit("0")
        waitUntil("rebuilt") { !vm.session.isRebuildPending }
        XCTAssertNil(vm.session.document.features.node(fillet))
    }

    /// The tap on empty space that applies a sized blend may land just off the
    /// body beside the edge being rounded: it still applies, and does not take
    /// the edge out of the pick.
    func testTapJustOffTheBodyBesideThePickedEdgeAppliesTheBlend() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        vm.blendValue = 2.0
        XCTAssertTrue(vm.canCommitBlend)
        vm.tapInput = .pencil
        defer { vm.tapInput = .pointer }
        // 6 pt in front of the front face (z = 15).
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 30, 15.06), direction: SIMD3(0, -1, 0))))
        if case .pickingBlendEdges = vm.mode { XCTFail("the tap must apply the blend") }
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
    }

    /// The same tap with a round so wide that its lower border is nearer to
    /// the opposite edge than to the one being rounded: it applies, and adds
    /// no edge. On a tall body, and on a plate thinner than the tap's reach.
    func testTapJustOffTheBodyBesideAWideRoundAppliesTheBlend() throws {
        for (height, radius) in [(12.0, 8.0), (0.08, 0.06)] {
            let (vm, body) = try editor(height: height)
            let before = try bodyVolume(vm, body.id)
            try pickTopFrontEdge(vm, body: body, kind: .fillet)
            vm.blendValue = radius
            XCTAssertTrue(vm.canCommitBlend, "height \(height)")
            vm.tapInput = .pencil
            defer { vm.tapInput = .pointer }
            vm.handle(.tap(ray: Ray(origin: SIMD3(0, 30, 15.06), direction: SIMD3(0, -1, 0))))
            if case .pickingBlendEdges = vm.mode {
                XCTFail("height \(height): must apply; edges picked: \(vm.blendSelectedEdges.count)")
            }
            XCTAssertLessThan(try bodyVolume(vm, body.id), before, "height \(height)")
        }
    }

    /// Beside an edge that is not picked, the tap adds it while a wide round
    /// is showing, also on a plate thinner than the tap's reach.
    func testTapJustOffTheBodyBesideAnotherEdgeAddsItToAWideRound() throws {
        for (height, radius) in [(12.0, 8.0), (0.08, 0.06)] {
            let (vm, body) = try editor(height: height)
            try pickTopFrontEdge(vm, body: body, kind: .fillet)
            vm.blendValue = radius
            vm.tapInput = .pencil
            defer { vm.tapInput = .pointer }
            // 6 pt outside the right face (x = 15), from above.
            vm.handle(.tap(ray: Ray(origin: SIMD3(15.06, 30, 0), direction: SIMD3(0, -1, 0))))
            XCTAssertEqual(vm.blendSelectedEdges.count, 2, "height \(height)")
            let added = try XCTUnwrap(vm.blendSelectedEdges.last).midpoint
            XCTAssertEqual(added.x, 15, accuracy: 1e-3)
            XCTAssertEqual(added.y, Float(height), accuracy: 1e-3, "the top edge, height \(height)")
        }
    }

    func testBlendCommitDuringSettleWaitsAndCanBeCancelled() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0.2
        vm.blendValue = 2.0
        vm.endBlendDrag()
        vm.commitBlend()
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0
        XCTAssertTrue(vm.isComputingBlendCommit, "card shows while waiting")
        vm.cancelBlendCommit()
        XCTAssertFalse(vm.isComputingBlendCommit)
        if case .pickingBlendEdges = vm.mode {} else { XCTFail("Cancel keeps blend armed") }
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
        waitUntil("settled") { !vm.isSettlingBlendDrag && vm.blendPreview != nil }
        vm.commitBlend()
        waitUntil("committed") {
            if case .pickingBlendEdges = vm.mode { return false }
            return true
        }
        XCTAssertFalse(vm.isComputingBlendCommit)
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
    }

    func testBlendCancelAfterCancellingSlowCommitNeverWaits() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        vm.blendValue = 2.0
        // Force a fresh detached commit by dropping the built preview while keeping the value.
        vm.blendPreview = nil
        EditorViewModel.BlendPreviewDebug.reset()
        EditorViewModel.BlendPreviewDebug.commitBuildDelay = 2
        vm.commitBlend()
        XCTAssertTrue(vm.isComputingBlendCommit)
        waitUntil("detached commit copied source") { EditorViewModel.BlendPreviewDebug.counts.all >= 1 }
        vm.cancelBlendCommit()
        let started = Date()
        vm.cancelBlend()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        if case .pickingBlendEdges = vm.mode { XCTFail("blend must close on cancel") }
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
    }

    func testBlendKnownRefusalReportsAtOnceWithoutKernel() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        vm.blendValue = 100
        XCTAssertNil(vm.blendPreview)
        XCTAssertNotNil(vm.blendPreviewFailure)
        EditorViewModel.BlendPreviewDebug.reset()
        vm.commitBlend()
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0, "no kernel run")
        XCTAssertFalse(vm.isComputingBlendCommit)
        XCTAssertNotNil(vm.errorMessage)
        if case .pickingBlendEdges = vm.mode {} else { XCTFail("refusal keeps tool armed") }
        XCTAssertEqual(try bodyVolume(vm, body.id), before, accuracy: 1e-9)
    }

    func testBlendDragRefusalTurnsRedAndReleaseRestoresTheStartPreview() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        let initialBrep = try XCTUnwrap(vm.blendPreview?.brep)

        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()

        vm.blendValue = 2.0
        waitUntil("2.0 builds") {
            vm.blendPreview?.brep != nil
                && vm.blendPreview?.brep !== initialBrep
                && EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
        }

        vm.blendValue = 100
        waitUntil("refusal turns the arrow red") {
            EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0 && vm.blendDragPastLimit
        }
        XCTAssertNil(vm.blendPreview, "past the limit the part shows as it was")
        XCTAssertEqual(vm.pullArrowState?.isValid, false)
        XCTAssertFalse(vm.canCommitBlend)

        vm.endBlendDrag()
        XCTAssertFalse(vm.isSettlingBlendDrag, "a red release restores at once")
        XCTAssertFalse(vm.blendDragPastLimit)
        XCTAssertEqual(vm.blendValue, 1.0, accuracy: 1e-9, "back to where the drag started")
        XCTAssertTrue(vm.blendPreview?.brep === initialBrep)

        EditorViewModel.BlendPreviewDebug.reset()
        vm.commitBlend()
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0, "the start preview is reused on commit")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === initialBrep)
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
        if case .pickingBlendEdges = vm.mode { XCTFail("blend must close after commit") }
    }

    func testBlendDragPauseRefusalTurnsRedAndReleaseRestoresTheStartPreview() throws {
        let priorPauseDelay = EditorViewModel.approxPauseDelay
        let priorBudget = EditorViewModel.exactBlendDragBudget
        defer {
            EditorViewModel.approxPauseDelay = priorPauseDelay
            EditorViewModel.exactBlendDragBudget = priorBudget
        }
        EditorViewModel.approxPauseDelay = 0.05
        EditorViewModel.exactBlendDragBudget = 0

        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        let initialBrep = try XCTUnwrap(vm.blendPreview?.brep)

        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.reset()

        vm.blendValue = 2.0
        waitUntil("2.0 pause lands") {
            vm.blendPreview?.brep != nil
                && vm.blendPreview?.brep !== initialBrep
                && EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
        }
        XCTAssertFalse(OCCTKernel.isKnownValid(try XCTUnwrap(vm.blendPreview?.brep)),
                       "a pause preview mid-drag is unvalidated")

        vm.blendValue = 100
        waitUntil("pause refusal turns the arrow red") {
            EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0 && vm.blendDragPastLimit
        }
        XCTAssertNil(vm.blendPreview)
        XCTAssertNil(vm.approximateBlendPreview)

        vm.endBlendDrag()
        XCTAssertFalse(vm.isSettlingBlendDrag)
        XCTAssertEqual(vm.blendValue, 1.0, accuracy: 1e-9)
        let restored = try XCTUnwrap(vm.blendPreview?.brep)
        XCTAssertTrue(restored === initialBrep)
        XCTAssertTrue(OCCTKernel.isKnownValid(restored))

        EditorViewModel.BlendPreviewDebug.reset()
        vm.commitBlend()
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0)
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === initialBrep)
    }

    // MARK: Past the largest size (red arrow)

    private func withoutGridSnapping() -> Bool {
        let prior = AppSettings.shared.snapToGrid
        AppSettings.shared.snapToGrid = false
        return prior
    }

    private func knownCap(_ vm: EditorViewModel, _ kind: BlendKind) -> Double? {
        vm.blendDragCaps[kind].flatMap { $0 }
    }

    private func openPick(_ vm: EditorViewModel) {
        vm.mode = .idle
        // Right next to the top-front edge (y = 12, z = 15): an open pick.
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 30, 14.99), direction: SIMD3(0, -1, 0))))
        XCTAssertTrue(vm.blendKindOpen)
        XCTAssertFalse(vm.blendSelectedEdges.isEmpty)
    }

    private func pause(_ seconds: TimeInterval) {
        let waited = expectation(description: "pause")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { waited.fulfill() }
        wait(for: [waited], timeout: seconds + 5)
    }

    func testOpenPickPastTheCapShowsTheBodyAndReleaseGoesBackToZero() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        openPick(vm)
        XCTAssertEqual(vm.blendValue, 0)

        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: 2)
        waitUntil("chamfer cap known") { self.knownCap(vm, .chamfer) != nil }
        let cap = try XCTUnwrap(knownCap(vm, .chamfer))

        vm.updateBlendDrag(delta: cap + 3)
        XCTAssertTrue(vm.blendDragPastLimit)
        XCTAssertEqual(vm.blendValue, cap + 3, accuracy: 1e-9, "the arrow follows the finger")
        XCTAssertNil(vm.blendPreview)
        XCTAssertNil(vm.approximateBlendPreview)
        XCTAssertNil(vm.blendPreviewFailure)
        XCTAssertEqual(vm.pullArrowState?.isValid, false)
        XCTAssertFalse(vm.canCommitBlend)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == body.id && !$0.isGhost })
        XCTAssertFalse(vm.scene.bodies.contains { $0.isGhost })

        waitUntil("earlier jobs drain") { EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0 }
        EditorViewModel.BlendPreviewDebug.reset()
        vm.updateBlendDrag(delta: cap + 5)
        XCTAssertEqual(vm.blendValue, cap + 5, accuracy: 1e-9)
        vm.updateBlendDrag(delta: cap + 8)
        XCTAssertEqual(vm.blendValue, cap + 8, accuracy: 1e-9)
        pause(0.3)
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0, "no kernel build past the limit")
        XCTAssertTrue(vm.blendPreviewJobs.isIdle)
        XCTAssertTrue(vm.blendDragPastLimit)

        vm.endBlendDrag()
        XCTAssertFalse(vm.blendDragPastLimit)
        XCTAssertFalse(vm.isSettlingBlendDrag)
        XCTAssertEqual(vm.blendValue, 0)
        XCTAssertNil(vm.blendPreview)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
    }

    func testFromToolsPastTheCapReleaseRestoresTheStartAndApplyReusesIt() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .chamfer)
        XCTAssertEqual(vm.blendValue, 1)
        let initialBrep = try XCTUnwrap(vm.blendPreview?.brep)

        XCTAssertTrue(vm.beginBlendDrag())
        waitUntil("cap known") { vm.blendDragMax != nil }
        let cap = try XCTUnwrap(vm.blendDragMax)
        vm.updateBlendDrag(delta: cap + 4)
        XCTAssertTrue(vm.blendDragPastLimit)
        XCTAssertNil(vm.blendPreview)
        XCTAssertFalse(vm.canCommitBlend)

        vm.endBlendDrag()
        XCTAssertEqual(vm.blendValue, 1, accuracy: 1e-9)
        if case .pickingBlendEdges(.chamfer) = vm.mode {} else { XCTFail("kind kept") }
        XCTAssertTrue(vm.blendPreview?.brep === initialBrep)
        XCTAssertTrue(vm.canCommitBlend)

        waitUntil("drained") { EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0 }
        EditorViewModel.BlendPreviewDebug.reset()
        vm.commitBlend()
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0, "Apply reuses the restored preview")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === initialBrep)
    }

    func testBackBelowTheCapInTheSameDragPreviewsAgainAndReleaseKeepsIt() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)

        XCTAssertTrue(vm.beginBlendDrag())
        waitUntil("cap known") { vm.blendDragMax != nil }
        let cap = try XCTUnwrap(vm.blendDragMax)
        vm.updateBlendDrag(delta: cap + 4)
        XCTAssertTrue(vm.blendDragPastLimit)

        vm.updateBlendDrag(delta: 1)
        XCTAssertFalse(vm.blendDragPastLimit)
        XCTAssertEqual(vm.blendValue, 2, accuracy: 1e-9)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
        XCTAssertTrue(vm.approximateBlendPreview != nil || vm.blendPreview != nil, "the preview returns at once")

        vm.endBlendDrag()
        waitUntil("settled") { !vm.isSettlingBlendDrag && !vm.isDraggingBlendSize }
        XCTAssertEqual(vm.blendValue, 2, accuracy: 1e-9)
        XCTAssertNotNil(vm.blendPreview?.brep)
        XCTAssertEqual(vm.blendLastBuilt?.value ?? -1, 2, accuracy: 1e-9)
    }

    func testReleaseBeforeTheCapIsKnownSettlesBackToTheStart() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        let initialBrep = try XCTUnwrap(vm.blendPreview?.brep)

        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: 99)
        XCTAssertNil(vm.blendDragMax, "the cap is not known yet")
        XCTAssertEqual(vm.blendValue, 100, accuracy: 1e-9)
        vm.endBlendDrag()
        waitUntil("refused release goes back") {
            !vm.isSettlingBlendDrag && !vm.isDraggingBlendSize && vm.blendValue == 1
        }
        XCTAssertFalse(vm.blendDragPastLimit)
        XCTAssertTrue(vm.blendPreview?.brep === initialBrep)
    }

    func testASettleThatTimesOutGoesBackToTheStart() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        let initialBrep = try XCTUnwrap(vm.blendPreview?.brep)

        EditorViewModel.BlendPreviewDebug.capDelay = 1
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0.5
        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: 2)
        vm.endBlendDrag()
        XCTAssertTrue(vm.isSettlingBlendDrag)
        XCTAssertEqual(vm.blendValue, 3, accuracy: 1e-9)
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0

        // The settling build comes back as a time-out: not a final refusal.
        // (The waiting job is the validated one; finish the running one first.)
        let request = vm.blendInputs(.fillet, source: body, skipValidation: false)
        let first = try XCTUnwrap(vm.blendPreviewJobs.running)
        vm.finishBlendPreviewJob(.init(id: first, request: request),
                                 built: (nil, "the operation exceeded the kernel deadline", false))
        XCTAssertFalse(vm.isSettlingBlendDrag)
        XCTAssertFalse(vm.isDraggingBlendSize)
        XCTAssertEqual(vm.blendValue, 1, accuracy: 1e-9, "size and preview agree again")
        XCTAssertTrue(vm.blendPreview?.brep === initialBrep)
        XCTAssertTrue(vm.canCommitBlend)
        waitUntil("drained") { vm.blendPreviewJobs.isIdle }
        XCTAssertEqual(vm.blendValue, 1, accuracy: 1e-9)
        XCTAssertTrue(vm.blendPreview?.brep === initialBrep, "a late result is not shown")
    }

    func testARegrabDuringTheSettleGoesBackToTheSizeLetGoAt() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)

        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0.3
        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: 2)
        vm.endBlendDrag()
        XCTAssertTrue(vm.isSettlingBlendDrag)

        // Grabbed again before 3 mm has built, and let go while red.
        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0
        waitUntil("cap known") { vm.blendDragMax != nil }
        vm.updateBlendDrag(delta: try XCTUnwrap(vm.blendDragMax) + 3)
        XCTAssertTrue(vm.blendDragPastLimit)
        vm.endBlendDrag()
        XCTAssertFalse(vm.blendDragPastLimit)
        XCTAssertEqual(vm.blendValue, 3, accuracy: 1e-9, "where THIS drag started")
        waitUntil("settled") { !vm.isSettlingBlendDrag && !vm.isDraggingBlendSize }
        XCTAssertEqual(vm.blendValue, 3, accuracy: 1e-9)
        XCTAssertEqual(vm.blendLastBuilt?.value ?? -1, 3, accuracy: 1e-9)
        XCTAssertTrue(vm.canCommitBlend)
    }

    func testARegrabFromASizeThatDoesNotBuildGoesBackToTheLastGoodState() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        let initialBrep = try XCTUnwrap(vm.blendPreview?.brep)

        // Let go at 100 mm before anything says it is too much, then again.
        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: 99)
        vm.endBlendDrag()
        XCTAssertTrue(vm.isSettlingBlendDrag)
        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: 5)
        vm.endBlendDrag()
        waitUntil("back to the last good state") {
            !vm.isSettlingBlendDrag && !vm.isDraggingBlendSize && vm.blendValue == 1
        }
        XCTAssertTrue(vm.blendPreview?.brep === initialBrep)
    }

    func testARegrabFromZeroGoesBackToZero() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .fillet)

        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0.3
        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: 1)
        vm.updateBlendDrag(delta: -1)
        XCTAssertEqual(vm.blendValue, 0)
        vm.endBlendDrag()
        XCTAssertTrue(vm.isSettlingBlendDrag, "the first tick's job is still running")

        XCTAssertTrue(vm.beginBlendDrag())
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = 0
        waitUntil("cap known") { vm.blendDragMax != nil }
        vm.updateBlendDrag(delta: try XCTUnwrap(vm.blendDragMax) + 3)
        XCTAssertTrue(vm.blendDragPastLimit)
        vm.endBlendDrag()
        XCTAssertFalse(vm.isSettlingBlendDrag)
        XCTAssertFalse(vm.isDraggingBlendSize)
        waitUntil("drained") { vm.blendPreviewJobs.isIdle }
        XCTAssertEqual(vm.blendValue, 0, "where THIS drag started")
        XCTAssertNil(vm.blendPreview, "the plain solid")
    }

    func testAnEmptyTapWhileTheReleaseSettlesKeepsThePick() throws {
        let (vm, cap) = try releaseRoundedUp(capDelay: 0.6, buildDelay: 0)
        waitUntil("the rounded size is refused") { vm.blendDragRoundedRelease?.refused == true }
        let emptySpace = Ray(origin: SIMD3(500, 30, 500), direction: SIMD3(0, -1, 0))
        vm.handle(.tap(ray: emptySpace))
        if case .pickingBlendEdges(.chamfer) = vm.mode {} else { XCTFail("the tool stays open") }
        XCTAssertFalse(vm.blendSelectedEdges.isEmpty)
        waitUntil("settled") { !vm.isSettlingBlendDrag && !vm.isDraggingBlendSize }
        XCTAssertEqual(vm.blendValue, cap, accuracy: 0.01)

        // Once settled the same tap applies it (not merely closes the tool).
        let id = try XCTUnwrap(vm.session.document.bodies.first?.id)
        let before = try bodyVolume(vm, id)
        vm.handle(.tap(ray: emptySpace))
        waitUntil("applied") {
            if case .pickingBlendEdges = vm.mode { return false }
            return true
        }
        XCTAssertLessThan(try bodyVolume(vm, id), before - 1, "the chamfer is on the body")
    }

    /// A block 11.8 mm high: just under its largest chamfer the grid rounds
    /// up to 12 mm, which the edge can't take, and the finger lifts before the
    /// maximum is known.
    private func releaseRoundedUp(capDelay: Double, buildDelay: Double,
                                  apply: Bool = false) throws -> (EditorViewModel, Double) {
        let prior = AppSettings.shared.snapToGrid
        defer { AppSettings.shared.snapToGrid = prior }
        let (vm, body) = try editor(height: 11.8)
        try pickTopFrontEdge(vm, body: body, kind: .chamfer)
        let brep = try XCTUnwrap(body.brep)
        let mids = vm.blendSelectedEdges.map {
            SIMD3(Double($0.midpoint.x), Double($0.midpoint.y), Double($0.midpoint.z))
        }
        let cap = OCCTKernel.maxChamferDistance(brep, at: mids,
                                                tolerance: OCCTKernel.matchTolerance(for: brep))
        AppSettings.shared.snapToGrid = true
        let raw = cap - 0.02
        XCTAssertGreaterThan(vm.gridSnappedLength(raw), cap + 1e-6,
                             "the grid step \(vm.dragStepMM) rounds \(raw) past the maximum \(cap)")

        EditorViewModel.BlendPreviewDebug.capDelay = capDelay
        EditorViewModel.BlendPreviewDebug.previewBuildDelay = buildDelay
        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: raw - 1)
        XCTAssertGreaterThan(vm.blendValue, cap)
        vm.endBlendDrag()
        if apply { vm.commitBlend() }
        return (vm, cap)
    }

    func testAReleaseRoundedPastTheMaximumWaitsForItAndSettlesThere() throws {
        // The refusal comes first; the maximum after it.
        let (vm, cap) = try releaseRoundedUp(capDelay: 0.6, buildDelay: 0)
        waitUntil("the rounded size is refused") { vm.blendDragRoundedRelease?.refused == true }
        XCTAssertTrue(vm.isSettlingBlendDrag, "still waiting for the maximum")
        XCTAssertFalse(vm.canCommitBlend)
        waitUntil("settled") { !vm.isSettlingBlendDrag && !vm.isDraggingBlendSize }
        XCTAssertEqual(vm.blendValue, cap, accuracy: 0.01, "the maximum, not the start")
        XCTAssertEqual(vm.blendLastBuilt?.value ?? -1, vm.blendValue, accuracy: 1e-9)
        XCTAssertTrue(vm.canCommitBlend)
        XCTAssertNil(vm.blendDragRoundedRelease)
    }

    func testAReleaseRoundedPastTheMaximumSettlesThereWhenItComesFirst() throws {
        let (vm, cap) = try releaseRoundedUp(capDelay: 0, buildDelay: 0.6, apply: true)
        waitUntil("settled") { !vm.isSettlingBlendDrag && !vm.isDraggingBlendSize }
        XCTAssertEqual(vm.blendValue, cap, accuracy: 0.01)
        XCTAssertFalse(vm.isComputingBlendCommit, "no Apply left waiting")
        XCTAssertTrue(vm.canCommitBlend)
    }

    func testOpenPickCrossingToAFilletPastItsCapRestoresTheStartKind() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, _) = try editor()
        openPick(vm)

        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: 2)
        vm.endBlendDrag()
        waitUntil("chamfer 2 settles") { !vm.isSettlingBlendDrag && !vm.isDraggingBlendSize }
        if case .pickingBlendEdges(.chamfer) = vm.mode {} else { XCTFail("a chamfer") }
        let chamferBrep = try XCTUnwrap(vm.blendPreview?.brep)

        XCTAssertTrue(vm.beginBlendDrag())
        vm.updateBlendDrag(delta: -5)
        if case .pickingBlendEdges(.fillet) = vm.mode {} else { XCTFail("crossed to a fillet") }
        waitUntil("fillet cap known") { self.knownCap(vm, .fillet) != nil }
        let cap = try XCTUnwrap(knownCap(vm, .fillet))
        vm.updateBlendDrag(delta: -(2 + cap + 3))
        XCTAssertTrue(vm.blendDragPastLimit)
        XCTAssertEqual(vm.blendValue, cap + 3, accuracy: 1e-9)
        XCTAssertNil(vm.blendPreview)

        vm.endBlendDrag()
        if case .pickingBlendEdges(.chamfer) = vm.mode {} else { XCTFail("start kind restored") }
        XCTAssertEqual(vm.blendValue, 2, accuracy: 1e-9)
        XCTAssertTrue(vm.blendPreview?.brep === chamferBrep)
    }

    func testEditingAFilletPastTheCapShowsTheDocumentBodyAndReleaseRestoresTheRadius() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, _) = try editor(featureOwned: true)
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        vm.blendValue = 2
        XCTAssertNotNil(vm.blendPreview)
        vm.commitBlend()
        let fillet = try XCTUnwrap(vm.session.document.features.nodes.last {
            if case .fillet = $0.kind { return true } else { return false }
        })
        XCTAssertTrue(vm.beginBlendEdit(fillet.id))
        XCTAssertEqual(vm.blendValue, 2, accuracy: 1e-9)
        let editBrep = try XCTUnwrap(vm.blendPreview?.brep)

        XCTAssertTrue(vm.beginBlendDrag())
        waitUntil("cap known") { vm.blendDragMax != nil }
        let cap = try XCTUnwrap(vm.blendDragMax)
        vm.updateBlendDrag(delta: cap + 2)
        XCTAssertTrue(vm.blendDragPastLimit)
        XCTAssertNil(vm.blendPreview)
        XCTAssertNil(vm.approximateBlendPreview)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == body.id && !$0.isGhost },
                      "the document's own (filleted) body shows")

        vm.endBlendDrag()
        XCTAssertEqual(vm.blendValue, 2, accuracy: 1e-9, "the old radius")
        XCTAssertTrue(vm.blendPreview?.brep === editBrep)
        XCTAssertNotNil(vm.blendEditingFeature)
    }

    /// Opened with nothing changed, the preview is the document's own body:
    /// replaying every later step for it held up the tap.
    func testAFilletRowWithLaterStepsOpensWithoutReplayingThem() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        let (vm, _) = try editor(featureOwned: true)
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        vm.blendValue = 2
        vm.commitBlend()
        let fillet = try XCTUnwrap(vm.session.document.features.nodes.last)
        let sketch = Sketch(name: "Later", plane: .offsetGround(z: 0),
                            entities: [.rect(id: UUID(), min: SIMD2(60, 60), max: SIMD2(64, 64))])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        vm.session.recordAndRebuild([FeatureNode(name: "Extrude", kind: .extrude(
            profile: ProfileRef(sketchID: sketch.id, entityIDs: [sketch.entities[0].id], holeEntityIDs: [],
                                seedPoint: SIMD2(62, 62)),
            plane: PlaneRef(source: .sketch(sketch.id)), distance: Expr(value: 3), symmetric: false,
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []), extraProfiles: []),
            outputBodyIDs: [BodyID()])], title: "Extrude") {}
        waitUntil("rebuilt") { !vm.session.isRebuildPending }
        XCTAssertEqual(vm.session.document.bodies.count, 2)

        vm.selectHistoryRow(fillet.id)
        XCTAssertEqual(vm.blendEditingFeature, fillet.id)
        XCTAssertTrue(vm.showToolOptions)
        XCTAssertTrue(vm.bodyToolChangeKeepsOptions(), "opened from its row, the window stays")
        let shown = try XCTUnwrap(vm.session.document.body(with: body.id)?.brep)
        XCTAssertTrue(vm.blendPreview?.brep === shown)

        vm.blendValue = 3
        let resized = try XCTUnwrap(vm.blendPreview?.brep)
        XCTAssertFalse(resized === shown, "a new size is built")
        vm.cancelBlend()
    }

    func testAVariableDrivenSizeStaysDrivenWhenUntouched() throws {
        let snap = withoutGridSnapping()
        defer { AppSettings.shared.snapToGrid = snap }
        for kind in [BlendKind.fillet, .chamfer] {
            let (vm, _) = try editor(featureOwned: true)
            try pickTopFrontEdge(vm, body: try XCTUnwrap(vm.session.document.bodies.first), kind: kind)
            vm.blendValue = 2
            vm.commitBlend()
            let id = try XCTUnwrap(vm.session.document.features.nodes.last).id
            func size() -> Expr? {
                switch vm.session.document.features.node(id)?.kind {
                case let .fillet(_, _, size)?, let .chamfer(_, _, size)?: return size
                default: return nil
                }
            }
            let sizeName = try XCTUnwrap(vm.createVariable(holding: "3", preferredName: "size"))
            vm.editFeatureExpr(id, text: sizeName)
            waitUntil("rebuilt") { !vm.session.isRebuildPending }
            XCTAssertEqual(size(), Expr(value: 3, formula: sizeName))

            vm.selectHistoryRow(id)
            XCTAssertEqual(vm.blendEditingFeature, id)
            vm.commitBlend()
            waitUntil("rebuilt") { !vm.session.isRebuildPending }
            XCTAssertEqual(size(), Expr(value: 3, formula: sizeName), "applied unchanged")

            let variable = try XCTUnwrap(vm.session.document.variables.first)
            let drawn = vm.session.document.bodies.first?.meshRevision
            vm.setVariable(variable.id, name: variable.name, expression: "4")
            waitUntil("rebuilt") { !vm.session.isRebuildPending }
            XCTAssertEqual(size(), Expr(value: 4, formula: sizeName), "follows its variable")
            XCTAssertNotEqual(vm.session.document.bodies.first?.meshRevision, drawn, "and the body is rebuilt")

            // Changed while the step is open: the tool holds the old size.
            vm.selectHistoryRow(id)
            XCTAssertEqual(vm.blendValue, 4)
            vm.setVariable(variable.id, name: variable.name, expression: "3")
            XCTAssertNil(vm.blendEditingFeature)
            XCTAssertEqual(vm.mode, .idle)
            vm.commitBlend()
            waitUntil("rebuilt") { !vm.session.isRebuildPending }
            XCTAssertEqual(size(), Expr(value: 3, formula: sizeName))

            vm.selectHistoryRow(id)
            vm.blendValue = 2
            vm.showToolOptions = false
            vm.selectHistoryRow(id)
            XCTAssertEqual(vm.blendValue, 2, "its row tapped again keeps what is not applied yet")
            XCTAssertTrue(vm.showToolOptions, "and shows its options")
            vm.commitBlend()
            waitUntil("rebuilt") { !vm.session.isRebuildPending }
            XCTAssertEqual(size(), Expr(value: 2), "a new size is a plain number")
        }
    }

    func testBlendPreviewRevisionsNeverMeetScratchRevisions() throws {
        let base = EditorViewModel.blendPreviewRevisionBase
        for n: UInt64 in [0, 1, 2, 1000, 1 << 40] {
            XCTAssertNotEqual(base | n, DocumentSession.scratchRevisionBase + n)
            XCTAssertLessThan(DocumentSession.scratchRevisionBase + n, base)
        }
        let (vm, body) = try editor()
        try pickTopFrontEdge(vm, body: body, kind: .chamfer)
        let revision = try XCTUnwrap(vm.blendPreview?.meshRevision)
        XCTAssertEqual(revision & base, base)
        XCTAssertFalse(vm.session.document.bodies.contains { $0.meshRevision == revision })
    }

    func testBlendValueEditsAreIgnoredDuringInFlightCommit() throws {
        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
        try pickTopFrontEdge(vm, body: body, kind: .fillet)
        vm.blendValue = 2.0
        let originalValue = vm.blendValue
        // Force a fresh detached commit by dropping the built preview while keeping the value.
        vm.blendPreview = nil
        EditorViewModel.BlendPreviewDebug.reset()
        EditorViewModel.BlendPreviewDebug.commitBuildDelay = 0.25
        defer { EditorViewModel.BlendPreviewDebug.reset() }

        vm.commitBlend()
        XCTAssertTrue(vm.isComputingBlendCommit)

        vm.blendValue = 3.5
        XCTAssertEqual(vm.blendValue, originalValue, accuracy: 1e-9)

        waitUntil("committed") { !vm.isComputingBlendCommit }
        if case .pickingBlendEdges = vm.mode { XCTFail("blend must close after commit") }
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 1)
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
    }
}
#endif

/// The size a blend drag shows and whether its arrow is red.
final class BlendDragSizeTests: XCTestCase {
    private func size(_ raw: Double, snapped: Double? = nil, cap: Double?, refused: Double? = nil)
        -> (value: Double, pastLimit: Bool) {
        EditorViewModel.blendDragSize(raw: raw, snapped: snapped ?? raw, cap: cap, refused: refused)
    }

    func testBelowTheCapIsTheSnappedSize() {
        let r = size(3.2, snapped: 3, cap: 7.4)
        XCTAssertEqual(r.value, 3)
        XCTAssertFalse(r.pastLimit)
    }

    func testAtTheCapIsTheCap() {
        let r = size(7.4, cap: 7.4)
        XCTAssertEqual(r.value, 7.4)
        XCTAssertFalse(r.pastLimit)
    }

    func testJustUnderTheCapWithSnappingReachesTheCap() {
        // Snapped up past the cap: the cap itself.
        XCTAssertEqual(size(7.3, snapped: 8, cap: 7.4).value, 7.4)
        // The cap nearer than the grid step below.
        let r = size(7.3, snapped: 7, cap: 7.4)
        XCTAssertEqual(r.value, 7.4)
        XCTAssertFalse(r.pastLimit)
        // The grid step nearer: it wins.
        XCTAssertEqual(size(7.1, snapped: 7, cap: 7.4).value, 7)
    }

    func testAboveTheCapFollowsTheFingerAndIsPast() {
        let r = size(9.3, snapped: 9, cap: 7.4)
        XCTAssertTrue(r.pastLimit)
        XCTAssertEqual(r.value, 9, "snapped while that stays above the cap")
        let raw = size(7.6, snapped: 7, cap: 7.4)
        XCTAssertTrue(raw.pastLimit)
        XCTAssertEqual(raw.value, 7.6, "raw when the snapped size falls under the cap")
    }

    func testUnknownCapIsTheSnappedSize() {
        let r = size(42.3, snapped: 42, cap: nil)
        XCTAssertEqual(r.value, 42)
        XCTAssertFalse(r.pastLimit)
    }

    func testARecordedRefusalIsTheLimit() {
        XCTAssertTrue(size(12, cap: nil, refused: 12).pastLimit)
        XCTAssertTrue(size(15, cap: nil, refused: 12).pastLimit)
        XCTAssertFalse(size(11, cap: nil, refused: 12).pastLimit)
        XCTAssertTrue(size(7, cap: 7.4, refused: 6.5).pastLimit, "counts with a cap too")
    }
}
