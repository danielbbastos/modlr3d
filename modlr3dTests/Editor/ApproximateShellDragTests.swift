//
//  ApproximateShellDragTests.swift
//  modlr3dTests
//
//  Shell's arrow drag follows the chamfer/fillet drag policy: the cheap
//  `ApproximateShell` mesh per tick on a slow body (exact on pause and
//  release), the exact build every tick on a fast one, a refusal held at the
//  last thickness that built, and a commit that only ever records a
//  validated B-rep.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class ApproximateShellDragTests: XCTestCase {

    private static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        waitUntil("in-flight shell jobs finish") {
            EditorViewModel.ShellPreviewDebug.previewJobsInFlight == 0
        }
        EditorViewModel.approxPauseDelay = 0.2
        EditorViewModel.exactShellDragBudget = 0.12
        EditorViewModel.shellCapSearchEnabled = true
        EditorViewModel.ShellPreviewDebug.reset()
        ApproximateShell.Debug.reset()
        #endif
        super.tearDown()
    }

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Approx Shell Drag")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// A 10 mm analytic box (y 0…10), Shell armed on it with the top open,
    /// the plan and the first exact preview landed.
    private func armedBox() throws -> (EditorViewModel, Body) {
        let vm = try makeViewModel()
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let body = try XCTUnwrap(STEPKit.body(from: brep, name: "Box", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        vm.toggleSelection(of: body.id)
        vm.beginShell()
        openTop(vm)
        return (vm, body)
    }

    private func openTop(_ vm: EditorViewModel) {
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
        waitUntil("plan and exact preview land") {
            vm.usableShellPlan != nil && !vm.isSettlingShellPreview && vm.shellPreview != nil
                && vm.approximateShellPreview == nil
        }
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

    private func settled(_ vm: EditorViewModel) -> Bool {
        !vm.shellPreviewSession.isSettlingDrag && !vm.isDraggingShellThickness
            && vm.shellPreviewJobs.isIdle
    }

    private func directVolume(_ body: Body, _ t: Double, _ corner: ShellCorner) throws -> Double {
        let brep = try XCTUnwrap(body.brep)
        return OCCTKernel.volume(try OCCTKernel.shellResult(
            brep, openingAt: [SIMD3(0, 10, 0)], thickness: t,
            tolerance: OCCTKernel.matchTolerance(for: brep), corner: corner).get())
    }

    #if DEBUG
    // MARK: Fast and slow bodies

    func testFastDragSwitchesToExactAndStays() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        EditorViewModel.ShellPreviewDebug.reset()
        vm.shellThickness = 1.5
        XCTAssertEqual(try XCTUnwrap(vm.approximateShellPreview).thickness, 1.5, accuracy: 1e-9,
                       "the stopgap shows until the first exact result")
        waitUntil("first exact tick") {
            vm.shellPreviewJobs.isIdle && vm.shellLastBuilt.map { abs($0.thickness - 1.5) < 1e-9 } == true
        }
        XCTAssertTrue(vm.shellDragShownExact)
        XCTAssertNil(vm.approximateShellPreview)
        vm.shellThickness = 1.0
        XCTAssertNil(vm.approximateShellPreview, "no stopgap once exact showed")
        XCTAssertNotNil(vm.shellPreview)
        waitUntil("second exact tick") {
            vm.shellPreviewJobs.isIdle && vm.shellLastBuilt.map { abs($0.thickness - 1.0) < 1e-9 } == true
        }
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.main, 0, "nothing built on main")
        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
        XCTAssertTrue(OCCTKernel.isKnownValid(try XCTUnwrap(vm.shellPreview?.brep)), "released result validated")
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.main, 0)
    }

    func testSlowDragShowsMeshPerTickThenExactOnPauseAndRelease() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        EditorViewModel.ShellPreviewDebug.reset()
        ApproximateShell.Debug.reset()
        for t in [1.8, 1.6, 1.4] { vm.shellThickness = t }
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 0, "no kernel per tick")
        XCTAssertEqual(ApproximateShell.Debug.buildCount, 3)
        XCTAssertEqual(try XCTUnwrap(vm.approximateShellPreview).thickness, 1.4, accuracy: 1e-9)

        // A pause builds the exact once, off-main; the mesh stays mid-drag.
        EditorViewModel.approxPauseDelay = 0.05
        vm.shellThickness = 1.2
        waitUntil("pause build lands") {
            vm.shellPreviewJobs.isIdle && vm.shellLastBuilt.map { abs($0.thickness - 1.2) < 1e-9 } == true
        }
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 1)
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.main, 0)
        XCTAssertNotNil(vm.approximateShellPreview)

        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
        XCTAssertNil(vm.approximateShellPreview)
        XCTAssertTrue(OCCTKernel.isKnownValid(try XCTUnwrap(vm.shellPreview?.brep)), "released result validated")
        XCTAssertEqual(vm.shellThickness, 1.2, accuracy: 1e-9)
    }

    func testASlowExactBuildTurnsTheDragToTheMesh() throws {
        EditorViewModel.exactShellDragBudget = 0.05
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        EditorViewModel.ShellPreviewDebug.reset()
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0.2
        vm.shellThickness = 1.5
        waitUntil("slow exact lands") { vm.shellPreviewJobs.isIdle }
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0
        XCTAssertTrue(vm.shellDragExactTooSlow)
        let before = EditorViewModel.ShellPreviewDebug.counts.all
        vm.shellThickness = 1.0
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, before, "no exact job per tick")
        XCTAssertEqual(try XCTUnwrap(vm.approximateShellPreview).thickness, 1.0, accuracy: 1e-9)
        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
        XCTAssertNil(vm.approximateShellPreview)
    }

    // MARK: Refusal, zero, sign

    func testRefusalHoldsTurnsTheArrowRedAndSnapsBack() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        let start = vm.shellThickness
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 1.0
        waitUntil("1 mm builds") {
            vm.shellPreviewJobs.isIdle && vm.shellLastBuilt.map { abs($0.thickness - 1.0) < 1e-9 } == true
        }
        vm.shellThickness = 50
        waitUntil("refusal held") { vm.shellPreviewJobs.isIdle && vm.shellPreviewHeld }
        XCTAssertNotNil(vm.shellPreview, "the last good preview stays")
        XCTAssertEqual(vm.pullArrowState?.isValid, false, "red arrow")
        vm.endShellDrag()
        waitUntil("snapped back") { self.settled(vm) && !vm.shellPreviewHeld }
        XCTAssertEqual(vm.shellThickness, start, accuracy: 1e-9,
                       "releasing while red snaps back to the drag start")
        XCTAssertTrue(OCCTKernel.isKnownValid(try XCTUnwrap(vm.shellPreview?.brep)))
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
    }

    /// Once a drag observes a refusal on a side, dragging further on that side
    /// stays red without re-querying the kernel (so values past a dead zone
    /// cannot resurrect). Dragging back below the limit recovers; releasing
    /// while red snaps back to where the drag started.
    func testDraggingFurtherPastRefusalStaysRedWithoutRequeryingKernel() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        let start = vm.shellThickness
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 50
        waitUntil("refusal held") { vm.shellPreviewJobs.isIdle && vm.shellDragPastLimit }
        XCTAssertEqual(vm.pullArrowState?.isValid, false)

        EditorViewModel.ShellPreviewDebug.reset()
        for t in [60.0, 70.0, 82.0] {
            vm.shellThickness = t
            XCTAssertTrue(vm.shellDragPastLimit, "t=\(t) stays past limit")
            XCTAssertEqual(vm.pullArrowState?.isValid, false, "t=\(t) stays red")
        }
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 0,
                       "dragging further past refusal must not re-query OCCT")

        vm.shellThickness = 1.5
        XCTAssertFalse(vm.shellDragPastLimit)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)

        vm.shellThickness = 55
        XCTAssertTrue(vm.shellDragPastLimit)
        XCTAssertEqual(vm.pullArrowState?.isValid, false)
        vm.endShellDrag()
        waitUntil("snapped back to start") { self.settled(vm) && !vm.shellDragPastLimit }
        XCTAssertEqual(vm.shellThickness, start, accuracy: 1e-9)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
    }

    /// Once the hybrid inward cap lands, dragging past it turns the arrow red
    /// immediately with zero kernel calls; dragging back below recovers;
    /// releasing while red snaps back to where the drag started.
    func testHybridShellCapTurnsArrowRedImmediatelyWithoutQueryingKernel() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        waitUntil("exact hybrid cap lands") {
            vm.usableShellInwardCap?.isExact == true
        }
        let start = vm.shellThickness
        XCTAssertTrue(vm.beginShellDrag())
        EditorViewModel.ShellPreviewDebug.reset()

        vm.shellThickness = 50
        XCTAssertTrue(vm.shellDragPastLimit, "past hybrid cap turns red immediately")
        XCTAssertEqual(vm.pullArrowState?.isValid, false)
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 0,
                       "dragging past known cap must not call OCCT")

        vm.shellThickness = 1.5
        XCTAssertFalse(vm.shellDragPastLimit)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)

        vm.shellThickness = 50
        XCTAssertTrue(vm.shellDragPastLimit)
        vm.endShellDrag()
        waitUntil("snapped back to start") { self.settled(vm) && !vm.shellDragPastLimit }
        XCTAssertEqual(vm.shellThickness, start, accuracy: 1e-9)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
    }

    func testNonExactShellCapDoesNotHardBlockDrag() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        EditorViewModel.shellCapSearchEnabled = false
        let (vm, _) = try armedBox()
        let key = try XCTUnwrap(vm.currentShellCapKey)
        vm.shellInwardCap = EditorViewModel.ShellInwardCap(key: key, value: 0.5, isExact: false)
        XCTAssertTrue(vm.beginShellDrag())
        EditorViewModel.ShellPreviewDebug.reset()
        vm.shellThickness = 1.5
        XCTAssertFalse(vm.shellDragPastLimit, "non-exact estimate must not hard-block drag")
        waitUntil("exact tick past non-exact estimate") {
            vm.shellPreviewJobs.isIdle && vm.shellLastBuilt.map { abs($0.thickness - 1.5) < 1e-9 } == true
        }
        XCTAssertGreaterThan(EditorViewModel.ShellPreviewDebug.counts.all, 0,
                             "drag past non-exact estimate must still query OCCT")
        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
    }

    /// Dragging past the refusal limit and then back to 0 clears
    /// `shellDragPastLimit`, turns the arrow valid again, and releasing settles
    /// at 0 instead of snapping back to where the drag started.
    func testDraggingPastRefusalThenBackToZeroClearsPastLimitAndSettlesAtZero() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 50
        waitUntil("refusal held") { vm.shellPreviewJobs.isIdle && vm.shellDragPastLimit }
        XCTAssertEqual(vm.pullArrowState?.isValid, false)

        vm.shellThickness = 0
        XCTAssertFalse(vm.shellDragPastLimit, "returning to 0 clears past-limit state")
        XCTAssertEqual(vm.pullArrowState?.isValid, true, "arrow is valid at 0")

        vm.endShellDrag()
        waitUntil("settled at zero") { self.settled(vm) && !vm.shellDragPastLimit }
        XCTAssertEqual(vm.shellThickness, 0, accuracy: 1e-9)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
    }

    func testCrossingZeroDoesNotBlockAndASignChangeGetsItsOwnStopgap() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        let (vm, body) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 1.0
        waitUntil("inward exact") { vm.shellPreviewJobs.isIdle && vm.shellDragShownExact }
        // A slow job in the kernel: zero must not wait for it.
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0.5
        vm.shellThickness = 0.5
        waitUntil("job running") { EditorViewModel.ShellPreviewDebug.previewJobsInFlight > 0 }
        let started = Date()
        vm.shellThickness = 0
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.25, "zero does not drain the kernel gate")
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0
        XCTAssertNil(vm.shellPreview)
        XCTAssertNil(vm.approximateShellPreview)
        XCTAssertFalse(vm.canCommitShell)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == body.id && $0.renderMesh.triangleCount == body.render.triangleCount },
                      "at zero the plain source shows")

        vm.shellThickness = -1
        XCTAssertFalse(vm.shellDragShownExact)
        XCTAssertEqual(try XCTUnwrap(vm.approximateShellPreview).thickness, -1, accuracy: 1e-9,
                       "the new side has its stopgap")
        waitUntil("outward exact") { vm.shellPreviewJobs.isIdle && vm.shellDragShownExact }
        XCTAssertLessThan(try XCTUnwrap(vm.shellLastBuilt).thickness, 0, "never the other sign's result")
        XCTAssertNil(vm.approximateShellPreview)
        vm.endShellDrag()
        waitUntil("settles") { self.settled(vm) }
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.shellPreview?.brep)), 584, accuracy: 0.05)
    }

    /// Through zero and back to the very thickness the drag began with, let go
    /// before the pause: the release still builds it, so Apply works.
    func testASlowDragThroughZeroAndBackStillBuildsOnRelease() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        let start = vm.shellThickness
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 0
        XCTAssertNil(vm.shellPreview)
        vm.shellThickness = start
        XCTAssertNotNil(vm.approximateShellPreview)
        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
        XCTAssertNil(vm.approximateShellPreview)
        XCTAssertTrue(OCCTKernel.isKnownValid(try XCTUnwrap(vm.shellPreview?.brep)))
        XCTAssertTrue(vm.canCommitShell)
    }

    /// A slow drag past what the mesh can show: the last mesh stands only
    /// until an exact result nearer the current thickness lands.
    func testASlowDragPastTheMeshLimitShowsTheExactResult() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 1.4
        XCTAssertEqual(try XCTUnwrap(vm.approximateShellPreview).thickness, 1.4, accuracy: 1e-9)
        // No plan stands in for a thickness past the plan's limit.
        vm.approxShellPlan = (try XCTUnwrap(vm.currentShellPlanKey), nil)
        vm.shellThickness = 1.8
        waitUntil("exact lands") {
            vm.shellPreviewJobs.isIdle && vm.shellLastBuilt.map { abs($0.thickness - 1.8) < 1e-9 } == true
        }
        XCTAssertNil(vm.approximateShellPreview, "the 1.4 mm mesh must not hide the 1.8 mm wall")
        XCTAssertTrue(vm.isDraggingShellThickness)
        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
        XCTAssertEqual(vm.shellThickness, 1.8, accuracy: 1e-9)
    }

    /// On a slow body with a usable plan, dragging past `plan.maxInward`
    /// debounces exact builds through the pause timer instead of firing an
    /// exact kernel job on every tick.
    func testASlowDragPastFoldLimitDebouncesExactBuilds() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 0.08
        EditorViewModel.shellCapSearchEnabled = false
        let (vm, _) = try armedBox()
        let plan = try XCTUnwrap(vm.usableShellPlan)
        XCTAssertTrue(vm.beginShellDrag())
        EditorViewModel.ShellPreviewDebug.reset()
        vm.shellThickness = Double(plan.maxInward) + 1
        vm.shellThickness = Double(plan.maxInward) + 2
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 0,
                       "dragging past maxInward with a plan must debounce instead of submitting per tick")
        waitUntil("pause build fires") {
            EditorViewModel.ShellPreviewDebug.counts.all > 0 && vm.shellPreviewJobs.isIdle
        }
        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
    }

    /// The arrow's typed-value field goes with the last open face, however
    /// that face was closed, and does not come back with the next one.
    func testClosingTheLastFaceEndsTheArrowsTextField() throws {
        let (vm, _) = try armedBox()
        vm.beginExtrudeArrowEdit()
        vm.clearShellFaces()
        XCTAssertFalse(vm.editingExtrudeArrow, "cleared from the options")
        openTop(vm)
        XCTAssertFalse(vm.editingExtrudeArrow)
        vm.beginExtrudeArrowEdit()
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertTrue(vm.shellSelectedFaces.isEmpty)
        XCTAssertFalse(vm.editingExtrudeArrow, "tapped closed")
    }

    // MARK: Plans

    func testPlanIsReadyBeforeTheDragAndStalePlansAreDropped() throws {
        let (vm, _) = try armedBox()
        XCTAssertEqual(vm.approxShellPlan?.key, vm.currentShellPlanKey, "ready before the grab")
        XCTAssertNotNil(vm.usableShellPlan)
        vm.shellCorner = .round
        XCTAssertNil(vm.usableShellPlan, "the sharp plan does not serve round")
        vm.shellCorner = .sharp
        waitUntil("latest plan lands") { vm.approxShellPlanPending == nil && vm.usableShellPlan != nil }
        XCTAssertEqual(vm.approxShellPlan?.key.round, false)
        vm.clearShellFaces()
        XCTAssertNil(vm.usableShellPlan, "a face change invalidates the plan")
        waitUntil("closed plan lands") { vm.usableShellPlan != nil }
    }

    func testWithoutAPlanTheDragRunsExactPerTick() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let (vm, _) = try armedBox()
        vm.approxShellPlan = (try XCTUnwrap(vm.currentShellPlanKey), nil)
        XCTAssertTrue(vm.beginShellDrag())
        EditorViewModel.ShellPreviewDebug.reset()
        vm.shellThickness = 1.5
        XCTAssertNil(vm.approximateShellPreview)
        waitUntil("exact tick lands") {
            vm.shellPreviewJobs.isIdle && vm.shellLastBuilt.map { abs($0.thickness - 1.5) < 1e-9 } == true
        }
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.all, 1)
        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.counts.main, 0)
        vm.endShellDrag()
        waitUntil("settles") { self.settled(vm) }
    }

    func testANonDragChangeShowsTheMeshThenTheExact() throws {
        let (vm, _) = try armedBox()
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0.3
        vm.stepShellThickness(by: -5)
        XCTAssertEqual(vm.shellThickness, 1.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(vm.approximateShellPreview).thickness, 1.5, accuracy: 1e-9)
        waitUntil("exact lands") { vm.shellPreviewJobs.isIdle && vm.approximateShellPreview == nil }
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0
        XCTAssertTrue(OCCTKernel.isKnownValid(try XCTUnwrap(vm.shellPreview?.brep)))
        XCTAssertEqual(vm.shellLastBuilt?.thickness ?? 0, 1.5, accuracy: 1e-9)
    }

    // MARK: Commit

    func testCommitDuringASlowDragRecordsTheValidatedExact() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let (vm, body) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = -1
        XCTAssertNotNil(vm.approximateShellPreview)
        vm.commitShell()
        waitUntil("committed") { vm.mode == .idle && !vm.isComputingShellCommit }
        let committed = try XCTUnwrap(vm.session.document.body(with: body.id)?.brep)
        XCTAssertTrue(OCCTKernel.isKnownValid(committed))
        XCTAssertEqual(OCCTKernel.volume(committed), try directVolume(body, -1, .sharp), accuracy: 1e-6)
        XCTAssertNil(vm.approximateShellPreview)
    }

    func testCommitAfterAFastDragRecordsTheValidatedExact() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        let (vm, body) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = -1
        waitUntil("exact tick") { vm.shellPreviewJobs.isIdle && vm.shellDragShownExact }
        vm.endShellDrag()
        waitUntil("settles") { self.settled(vm) }
        vm.commitShell()
        waitUntil("committed") { vm.mode == .idle && !vm.isComputingShellCommit }
        let committed = try XCTUnwrap(vm.session.document.body(with: body.id)?.brep)
        XCTAssertTrue(OCCTKernel.isKnownValid(committed))
        XCTAssertEqual(OCCTKernel.volume(committed), try directVolume(body, -1, .sharp), accuracy: 1e-6)
    }

    // MARK: Clearing

    func testCancelUndoAndBodySwitchClearTheState() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let (vm, body) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 1.5
        XCTAssertNotNil(vm.approximateShellPreview)
        vm.cancelShell()
        XCTAssertNil(vm.approximateShellPreview)
        XCTAssertNil(vm.approxShellPlan)
        XCTAssertFalse(vm.isDraggingShellThickness)
        XCTAssertNil(vm.shellDragStartThickness)

        // Body switch: a second box; tapping it restarts the pick.
        vm.toggleSelection(of: body.id)
        vm.beginShell()
        openTop(vm)
        vm.stepShellThickness(by: 1)
        let other = try XCTUnwrap(STEPKit.body(
            from: try XCTUnwrap(OCCTKernel.primitiveShape(
                .box(width: 10, depth: 10, height: 10),
                placement: Transform3D(translation: [40, 0, 0]))), name: "Other", revision: 2))
        vm.session.perform(AddBodyCommand(body: other))
        vm.handle(.tap(ray: Ray(origin: SIMD3(40, 20, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.shellBodyID, other.id)
        XCTAssertNil(vm.approximateShellPreview)
        XCTAssertNotEqual(vm.approxShellPlan?.key.bodyID, body.id, "the old body's plan is dropped")

        // Undo (the second box goes): the tool resets.
        vm.undo()
        waitUntil("undo settles") { vm.mode != .pickingShellFaces }
        XCTAssertNil(vm.approximateShellPreview)
        XCTAssertNil(vm.approxShellPlan)
    }

    // MARK: Hidden edges

    func testHiddenEdgesShowOnTheShelledBodyExceptWhileDragging() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let (vm, body) = try armedBox()
        let other = try XCTUnwrap(STEPKit.body(
            from: try XCTUnwrap(OCCTKernel.primitiveShape(
                .box(width: 10, depth: 10, height: 10),
                placement: Transform3D(translation: [40, 0, 0]))), name: "Other", revision: 2))
        vm.session.perform(AddBodyCommand(body: other))
        func flagged() -> [BodyID] { vm.scene.bodies.filter(\.showsHiddenEdges).map(\.id) }
        XCTAssertEqual(flagged(), [body.id], "armed: only the shelled body")
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 1.5
        XCTAssertNotNil(vm.approximateShellPreview)
        XCTAssertEqual(flagged(), [], "off while dragging")
        vm.endShellDrag()
        XCTAssertEqual(flagged(), [body.id], "on again after release")
        waitUntil("settles") { self.settled(vm) }
        XCTAssertEqual(flagged(), [body.id])
        vm.cancelShell()
        XCTAssertEqual(flagged(), [])
    }

    func testHiddenEdgesShowWhileEditingFromHistory() async throws {
        let vm = try makeViewModel()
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
        await vm.session.rebuildsSettled()
        vm.toggleSelection(of: body.id)
        vm.beginShell()
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))
        vm.commitShell()
        await vm.session.rebuildsSettled()
        for _ in 0..<500 where vm.mode != .idle { try await Task.sleep(for: .milliseconds(20)) }
        await vm.session.rebuildsSettled()
        let shell = try XCTUnwrap(vm.session.document.features.nodes.last)
        XCTAssertTrue(vm.beginShellEdit(shell.id))
        let flagged = vm.scene.bodies.filter(\.showsHiddenEdges)
        XCTAssertEqual(flagged.map(\.id), [body.id])
        vm.cancelShell()
    }

    // MARK: After a refusal, a settle and on a scaled body

    /// Slow body: back inside the range that builds, the mesh shows again and
    /// the arrow is no longer red, without waiting for the next pause.
    func testDraggingBackFromARefusalClearsTheRedArrow() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 0.05
        let (vm, _) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 50
        waitUntil("refusal held") { vm.shellPreviewJobs.isIdle && vm.shellPreviewHeld }
        XCTAssertEqual(vm.pullArrowState?.isValid, false)
        EditorViewModel.approxPauseDelay = 10
        vm.shellThickness = 1.5
        XCTAssertNotNil(vm.approximateShellPreview)
        XCTAssertEqual(vm.pullArrowState?.isValid, true)
        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
        XCTAssertEqual(vm.shellThickness, 1.5, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(vm.shellLastBuilt).thickness, 1.5, accuracy: 1e-9)
    }

    /// The stepper pressed while a slow drag's release is still building gets
    /// its own validated build, and that is what ends up on screen.
    func testAChangeWhileAReleaseSettlesGetsItsOwnBuild() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let (vm, body) = try armedBox()
        XCTAssertTrue(vm.beginShellDrag())
        vm.shellThickness = 1.5
        EditorViewModel.ShellPreviewDebug.previewBuildDelay = 0.2
        vm.endShellDrag()
        XCTAssertTrue(vm.isDraggingShellThickness, "still settling")
        vm.stepShellThickness(by: 1)
        XCTAssertEqual(vm.shellThickness, 1.6, accuracy: 1e-9)
        waitUntil("the step's build lands") { self.settled(vm) }
        XCTAssertNil(vm.approximateShellPreview)
        let brep = try XCTUnwrap(vm.shellPreview?.brep)
        XCTAssertTrue(OCCTKernel.isKnownValid(brep))
        XCTAssertEqual(OCCTKernel.volume(brep), try directVolume(body, 1.6, .sharp), accuracy: 1e-6)
    }

    /// The kernel takes the thickness body-local, so on a body scaled 2× the
    /// arrow and the mesh both sit where the exact wall is.
    func testAScaledBodysArrowAndMeshMatchTheExactWall() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let vm = try makeViewModel()
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        var body = try XCTUnwrap(STEPKit.body(from: brep, name: "Box", revision: 1))
        body.transform.scale = 2
        vm.session.perform(AddBodyCommand(body: body))
        vm.toggleSelection(of: body.id)
        vm.beginShell()
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 40, 0), direction: SIMD3(0, -1, 0))))
        waitUntil("plan lands") { vm.usableShellPlan != nil && !vm.isSettlingShellPreview }
        XCTAssertTrue(vm.beginShellDrag())
        let start = vm.shellThickness
        // 2 world mm is 1 mm of wall (a whole grid step either way).
        vm.updateShellDrag(delta: -2)
        XCTAssertEqual(vm.shellThickness, start - 1, accuracy: 1e-9)
        let arrow = try XCTUnwrap(vm.pullArrowState)
        XCTAssertEqual(Double(simd_distance(arrow.origin, arrow.base ?? arrow.origin)),
                       vm.shellThickness * 2, accuracy: 1e-4)
        let mesh = try XCTUnwrap(vm.approximateShellPreview).mesh
        // The cavity floor, body-local: exactly the thickness above y = 0.
        let floor = mesh.positions.map { Double($0.y) }.filter { $0 > 1e-4 }.min()
        XCTAssertEqual(try XCTUnwrap(floor), vm.shellThickness, accuracy: 1e-4)
        vm.endShellDrag()
        waitUntil("release settles") { self.settled(vm) }
    }

    // MARK: Mesh-only bodies

    func testMeshOnlyDragInwardWorksAndOutwardIsRefused() throws {
        EditorViewModel.exactShellDragBudget = 60
        EditorViewModel.approxPauseDelay = 10
        let vm = try makeViewModel()
        var document = vm.session.document
        let body = Body(name: "Box", transform: .identity,
                        euclidMesh: .primitive(.box(width: 10, depth: 10, height: 10)),
                        revision: document.nextRevision())
        vm.session.perform(AddBodyCommand(body: body))
        XCTAssertNil(body.brep)
        vm.toggleSelection(of: body.id)
        vm.beginShell()
        openTop(vm)
        let start = vm.shellThickness
        XCTAssertTrue(vm.beginShellDrag())
        EditorViewModel.ShellPreviewDebug.reset()
        vm.shellThickness = 1.0
        waitUntil("inward lands off-main") {
            vm.shellPreviewJobs.isIdle && vm.shellLastBuilt.map { abs($0.thickness - 1.0) < 1e-9 } == true
        }
        XCTAssertNotNil(vm.shellPreview)
        vm.shellThickness = -1.0
        XCTAssertNil(vm.approximateShellPreview, "never approximated outward")
        waitUntil("outward refused, held") { vm.shellPreviewJobs.isIdle && vm.shellPreviewHeld }
        XCTAssertEqual(vm.pullArrowState?.isValid, false)
        vm.endShellDrag()
        waitUntil("snapped back") { self.settled(vm) && !vm.shellPreviewHeld }
        XCTAssertEqual(vm.shellThickness, start, accuracy: 1e-9,
                       "releasing while red snaps back to the drag start")
    }

    // MARK: Closed-body arrow

    func testNoArrowBeforeBodyIsPicked() throws {
        let vm = try makeViewModel()
        vm.beginShell()
        XCTAssertNil(vm.shellBodyID)
        XCTAssertNil(vm.shellArrowState)
        XCTAssertNil(vm.extrudeArrowLabel)
        XCTAssertFalse(vm.beginShellDrag())
    }

    func testClosedShellArrowDragAndHiddenEdges() throws {
        EditorViewModel.exactShellDragBudget = 0
        EditorViewModel.approxPauseDelay = 10
        let vm = try makeViewModel()
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let body = try XCTUnwrap(STEPKit.body(from: brep, name: "Box", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        vm.toggleSelection(of: body.id)
        vm.beginShell()
        XCTAssertTrue(vm.shellSelectedFaces.isEmpty)
        waitUntil("closed plan lands") { vm.usableShellPlan != nil && !vm.isSettlingShellPreview }

        let closedArrow = try XCTUnwrap(vm.shellArrowState)
        XCTAssertNotNil(vm.extrudeArrowLabel)
        XCTAssertTrue(vm.beginShellDrag())
        let start = vm.shellThickness
        vm.updateShellDrag(delta: 1)
        XCTAssertGreaterThan(vm.shellThickness, start)
        XCTAssertEqual(vm.scene.bodies.filter(\.showsHiddenEdges).map(\.id), [body.id],
                       "hidden edges stay on during a closed-shell drag")
        vm.endShellDrag()
        waitUntil("closed drag settles") { self.settled(vm) }
        XCTAssertNotNil(vm.shellPreview)
        XCTAssertNil(vm.approximateShellPreview)

        // Opening the top face moves the arrow to its boundary and closes any text edit.
        vm.beginExtrudeArrowEdit()
        XCTAssertTrue(vm.editingExtrudeArrow)
        openTop(vm)
        XCTAssertFalse(vm.editingExtrudeArrow, "opening the first face closes the text field")
        let openArrow = try XCTUnwrap(vm.shellArrowState)
        let closedBase = try XCTUnwrap(closedArrow.base)
        let openBase = try XCTUnwrap(openArrow.base)
        XCTAssertGreaterThan(simd_distance(closedBase, openBase), 1.0)

        // Closing the last face moves the arrow back and closes any text edit.
        vm.beginExtrudeArrowEdit()
        XCTAssertTrue(vm.editingExtrudeArrow)
        vm.clearShellFaces()
        XCTAssertFalse(vm.editingExtrudeArrow, "closing the last face closes the text field")
        let backBase = try XCTUnwrap(vm.shellArrowState?.base)
        XCTAssertLessThan(simd_distance(backBase, closedBase), 1e-4)
    }

    func testShellOpenedFromFacePaletteShowsLivePreviewAndArrow() throws {
        let vm = try makeViewModel()
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 10, depth: 10, height: 10), placement: .identity))
        let body = try XCTUnwrap(STEPKit.body(from: brep, name: "Box", revision: 1))
        vm.session.perform(AddBodyCommand(body: body))
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.mode, .faceSelected(body.id))

        let palette = ToolPaletteView(viewModel: vm)
        XCTAssertTrue(palette.runFaceSubmenuShell())

        XCTAssertEqual(vm.shellBodyID, body.id)
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
        waitUntil("preview lands for preselected face") {
            vm.shellPreview != nil && !vm.isSettlingShellPreview
        }
        XCTAssertGreaterThan(vm.shellThickness, 0)
        XCTAssertNotNil(vm.shellArrowState)
    }

    func testReopeningShellStepKeepsSavedOpenFaces() async throws {
        let vm = try makeViewModel()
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
        await vm.session.rebuildsSettled()
        vm.toggleSelection(of: body.id)
        vm.beginShell()
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
        vm.shellThickness = 1.5
        vm.commitShell()
        await vm.session.rebuildsSettled()
        for _ in 0..<500 where vm.mode != .idle { try await Task.sleep(for: .milliseconds(20)) }
        await vm.session.rebuildsSettled()
        let shellNode = try XCTUnwrap(vm.session.document.features.nodes.last(where: {
            if case .shell = $0.kind { return true }
            return false
        }))
        XCTAssertTrue(vm.beginShellEdit(shellNode.id))
        XCTAssertEqual(vm.shellBodyID, body.id)
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
        XCTAssertEqual(vm.shellThickness, 1.5, accuracy: 1e-6)
        vm.cancelShell()
    }
    #endif
}
