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

    private func editor() throws -> (EditorViewModel, Body) {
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
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 30, depth: 30, height: 12), placement: .identity))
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

    func testBlendDragRefusalHoldPreservesSourceRevisionAndReusesHeldPreviewOnCommit() throws {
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
        let heldPreview = try XCTUnwrap(vm.blendPreview?.brep)

        let prevBuilds = EditorViewModel.BlendPreviewDebug.counts.all
        vm.blendValue = 100
        waitUntil("refusal holds preview") {
            EditorViewModel.BlendPreviewDebug.counts.all > prevBuilds
                && EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
                && vm.blendPreviewHeld
        }
        XCTAssertTrue(vm.blendPreview?.brep === heldPreview)

        vm.endBlendDrag()
        waitUntil("settled back to last built") { !vm.isSettlingBlendDrag && !vm.blendPreviewHeld }
        XCTAssertEqual(vm.blendValue, 2.0, accuracy: 1e-9)
        XCTAssertTrue(vm.blendPreview?.brep === heldPreview)

        EditorViewModel.BlendPreviewDebug.reset()
        vm.commitBlend()
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0, "held preview must be reused on commit")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === heldPreview)
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
        if case .pickingBlendEdges = vm.mode { XCTFail("blend must close after commit") }
    }

    func testBlendDragPauseRefusalHoldPromotesOffMainAndReusesHeldPreviewOnCommit() throws {
        let priorPauseDelay = EditorViewModel.approxPauseDelay
        defer { EditorViewModel.approxPauseDelay = priorPauseDelay }
        EditorViewModel.approxPauseDelay = 0.05

        let (vm, body) = try editor()
        let before = try bodyVolume(vm, body.id)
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
        let heldPreview = try XCTUnwrap(vm.blendPreview?.brep)
        XCTAssertFalse(OCCTKernel.isKnownValid(heldPreview), "pause-skipped drag preview must be unvalidated")

        let prevBuilds = EditorViewModel.BlendPreviewDebug.counts.all
        vm.blendValue = 100
        waitUntil("refusal holds unvalidated preview") {
            EditorViewModel.BlendPreviewDebug.counts.all > prevBuilds
                && EditorViewModel.BlendPreviewDebug.previewJobsInFlight == 0
                && vm.blendPreviewHeld
        }
        XCTAssertTrue(vm.blendPreview?.brep === heldPreview)
        XCTAssertFalse(OCCTKernel.isKnownValid(heldPreview))

        vm.endBlendDrag()
        XCTAssertTrue(vm.isSettlingBlendDrag, "release promotes held preview off-main")
        waitUntil("settled back to last built") { !vm.isSettlingBlendDrag && !vm.blendPreviewHeld }
        XCTAssertEqual(vm.blendValue, 2.0, accuracy: 1e-9)
        let settledBrep = try XCTUnwrap(vm.blendPreview?.brep)
        XCTAssertTrue(settledBrep === heldPreview, "promotion must preserve B-rep identity")
        XCTAssertTrue(OCCTKernel.isKnownValid(settledBrep), "release settle must validate held preview")

        EditorViewModel.BlendPreviewDebug.reset()
        vm.commitBlend()
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.counts.all, 0, "settled held preview must be reused on commit")
        let committed = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id })
        XCTAssertTrue(committed.brep === settledBrep)
        XCTAssertLessThan(try bodyVolume(vm, body.id), before)
        if case .pickingBlendEdges = vm.mode { XCTFail("blend must close after commit") }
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
