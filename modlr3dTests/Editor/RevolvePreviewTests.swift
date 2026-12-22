//
//  RevolvePreviewTests.swift
//  modlr3dTests
//
//  Revolve's live preview and ring drag (in the style of
//  `ApproximateShellDragTests`): the mesh per drag tick with no kernel job,
//  one exact build on a pause, the exact body on release, stale results
//  dropped, an invalid angle held and snapped back, Done waiting for the
//  exact build off the main actor, negative angles, cancel, and the axis
//  re-pick.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class RevolvePreviewTests: XCTestCase {

    private static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        waitUntil("in-flight revolve jobs finish") {
            EditorViewModel.RevolvePreviewDebug.jobsInFlight == 0
        }
        EditorViewModel.approxPauseDelay = 0.2
        EditorViewModel.RevolvePreviewDebug.reset()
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
        let project = Project(name: "Revolve Preview")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// A ground sketch: a 10 x 10 square at u 5…15, v 0…10, the axis line
    /// u = 0, a second usable line u = 20, and a short line u = 10 below the
    /// square whose line crosses it.
    private func ray(u: Double, v: Double) -> Ray {
        Ray(origin: SIMD3(Float(u), 20, Float(-v)), direction: SIMD3(0, -1, 0))
    }

    /// Revolve armed about u = 0 at a full turn, its exact body landed.
    private func armed() throws -> EditorViewModel {
        let vm = try makeViewModel()
        let sketch = Sketch(name: "S", plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(5, 0), max: SIMD2(15, 10)),
            .line(id: UUID(), a: SIMD2(0, -5), b: SIMD2(0, 15)),
            .line(id: UUID(), a: SIMD2(20, -5), b: SIMD2(20, 15)),
            .line(id: UUID(), a: SIMD2(10, -6), b: SIMD2(10, -2)),
        ])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        let hit = try XCTUnwrap(vm.profileHit(ray: ray(u: 10, v: 5)))
        vm.startExtrude(with: hit)
        vm.beginRevolveAxisPick()
        XCTAssertEqual(vm.mode, .pickingRevolveAxis)
        XCTAssertNil(vm.pullArrowState, "Extrude's arrow is gone while picking")
        XCTAssertNil(vm.extrudeArrowLabel)
        vm.handle(.tap(ray: ray(u: 0, v: 5)))
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertNotNil(vm.approximateRevolvePreview, "the mesh shows at once")
        XCTAssertNotNil(vm.revolveHandleState)
        waitUntil("exact 360 lands") { self.showsExact(vm, 360) }
        return vm
    }

    private func showsExact(_ vm: EditorViewModel, _ angle: Double) -> Bool {
        vm.revolvePreviewJobs.isIdle && vm.approximateRevolvePreview == nil
            && vm.toolContext?.angle == angle && vm.toolContext?.preview?.brep != nil
            && vm.revolveExact?.input.angle == angle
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

    /// Pappus: 10 x 10 square, centroid 10 from the axis.
    private func volume(_ degrees: Double) -> Double {
        100 * 2 * .pi * 10 * abs(degrees) / 360
    }

    /// The ray onto the ring at `degrees`, from the axis side the ring
    /// faces.
    private func ringRay(_ vm: EditorViewModel, _ degrees: Double) throws -> Ray {
        let handle = try XCTUnwrap(vm.revolveHandleState)
        let p = handle.point(atDegrees: degrees) - handle.axis * 30
        return Ray(origin: SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z)),
                   direction: SIMD3<Float>(Float(handle.axis.x), Float(handle.axis.y), Float(handle.axis.z)))
    }

    #if DEBUG
    func testOpensAtAFullTurnWithTheExactSolid() throws {
        let vm = try armed()
        let brep = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertTrue(OCCTKernel.isKnownValid(brep))
        XCTAssertEqual(OCCTKernel.volume(brep), volume(360), accuracy: volume(360) * 1e-3)
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.main, 0, "nothing built on main")
        let handle = try XCTUnwrap(vm.revolveHandleState)
        XCTAssertEqual(handle.radius, 10, accuracy: 1e-9)
        XCTAssertTrue(handle.isValid)
        XCTAssertNil(vm.pullArrowState, "no straight arrow for a revolve")
        XCTAssertEqual(vm.revolveAngleLabel, "360°")
        XCTAssertEqual(vm.revolvePreviewDrawable?.isTranslucent, false, "Auto shows a solid")
        vm.setBooleanOverride(.subtract)
        XCTAssertEqual(vm.revolvePreviewDrawable?.isTranslucent, true, "Subtract keeps the ghost")
    }

    func testAMovingDragRunsNoKernelAndAPauseValidatesOnce() throws {
        EditorViewModel.approxPauseDelay = 10
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.reset()
        XCTAssertTrue(vm.beginRevolveDrag(ray: try ringRay(vm, 0)))
        for degrees in stride(from: -10.0, through: -90, by: -10) {
            vm.updateRevolveDrag(ray: try ringRay(vm, degrees), screenAlong: 0)
        }
        XCTAssertEqual(vm.toolContext?.angle, -90, "left the full turn backwards: -90, not 270")
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.all, 0, "no kernel per tick")
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.meshBuilds, 9)
        XCTAssertEqual(vm.approximateRevolvePreview?.angle, -90)
        XCTAssertNil(vm.toolContext?.preview, "the exact 360 is not what is asked any more")

        EditorViewModel.approxPauseDelay = 0.05
        vm.updateRevolveDrag(ray: try ringRay(vm, -100), screenAlong: 0)
        waitUntil("the pause build lands") {
            vm.revolvePreviewJobs.isIdle && vm.revolveExact?.input.angle == -100
        }
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.all, 1)
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.main, 0)
        XCTAssertEqual(vm.approximateRevolvePreview?.angle, -100, "the mesh stays while the finger is down")

        vm.endRevolveDrag()
        XCTAssertTrue(showsExact(vm, -100), "already validated: the exact body shows on release")
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.all, 1, "and is not built again")
    }

    func testReleaseShowsTheExactBody() throws {
        EditorViewModel.approxPauseDelay = 10
        let vm = try armed()
        XCTAssertTrue(vm.beginRevolveDrag(ray: try ringRay(vm, 0)))
        vm.updateRevolveDrag(ray: try ringRay(vm, 30), screenAlong: 0)
        vm.updateRevolveDrag(ray: try ringRay(vm, 90), screenAlong: 0)
        vm.endRevolveDrag()
        XCTAssertEqual(vm.approximateRevolvePreview?.angle, 90, "the mesh until the exact lands")
        waitUntil("exact 90 lands") { self.showsExact(vm, 90) }
        let brep = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertTrue(OCCTKernel.isKnownValid(brep))
        XCTAssertEqual(OCCTKernel.volume(brep), volume(90), accuracy: volume(90) * 1e-3)
    }

    func testAStaleResultIsDropped() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveAngle(90)
        vm.setRevolveAngle(180)
        XCTAssertEqual(vm.approximateRevolvePreview?.angle, 180)
        waitUntil("the 90 build lands") { vm.revolveExact?.input.angle == 90 }
        XCTAssertNil(vm.toolContext?.preview, "a result for 90 never stands for 180")
        XCTAssertEqual(vm.approximateRevolvePreview?.angle, 180, "the mesh stays")
        waitUntil("exact 180 lands") { self.showsExact(vm, 180) }
        let brep = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertEqual(OCCTKernel.volume(brep), volume(180), accuracy: volume(180) * 1e-3)
    }

    func testZeroHoldsTheLastSolidAndReleaseSnapsBack() throws {
        EditorViewModel.approxPauseDelay = 10
        let vm = try armed()
        XCTAssertTrue(vm.beginRevolveDrag(ray: try ringRay(vm, 0)))
        vm.updateRevolveDrag(ray: try ringRay(vm, 10), screenAlong: 0)
        XCTAssertEqual(vm.toolContext?.angle, 10)
        vm.updateRevolveDrag(ray: try ringRay(vm, 0), screenAlong: 0)
        XCTAssertEqual(vm.toolContext?.angle, 0)
        XCTAssertEqual(vm.revolveHandleState?.isValid, false, "red handles")
        XCTAssertNotNil(vm.revolveInvalidReason)
        XCTAssertEqual(vm.approximateRevolvePreview?.angle, 10, "the last good solid stays")
        XCTAssertNotNil(vm.revolvePreviewDrawable)
        vm.endRevolveDrag()
        XCTAssertEqual(vm.toolContext?.angle, 10, "released at 0: back to the last good angle")
        XCTAssertEqual(vm.revolveHandleState?.isValid, true)
        XCTAssertNil(vm.revolveInvalidReason)
        waitUntil("exact 10 lands") { self.showsExact(vm, 10) }
    }

    func testDoneWhileTheBuildRunsWaitsThenCommitsTheExactBRep() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveAngle(90)
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit, "waits for the exact build off the main actor")
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
        XCTAssertNotNil(vm.toolContext, "still in the tool meanwhile")
        waitUntil("committed") {
            vm.toolContext == nil && vm.session.document.bodies.count == 1 && !vm.session.isRebuildPending
        }
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        let brep = try XCTUnwrap(body.brep, "an exact B-rep is committed")
        XCTAssertEqual(OCCTKernel.volume(brep), volume(90), accuracy: volume(90) * 1e-3)
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.main, 0)
        XCTAssertNil(vm.approximateRevolvePreview)
    }

    /// Typing while a Done waits must not drop that Done.
    func testTheAngleIsFixedWhileADoneWaits() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveAngle(90)
        vm.beginRevolveAngleEdit()
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit)
        XCTAssertFalse(vm.editingRevolveAngle, "an open field closes")
        vm.beginRevolveAngleEdit()
        XCTAssertFalse(vm.editingRevolveAngle)
        vm.commitRevolveAngleEdit("45")
        vm.stepRevolveAngle(up: true)
        vm.reopenRevolveAxisPick()
        XCTAssertEqual(vm.toolContext?.angle, 90)
        XCTAssertEqual(vm.mode, .extruding)
        waitUntil("committed") {
            vm.toolContext == nil && vm.session.document.bodies.count == 1 && !vm.session.isRebuildPending
        }
        let brep = try XCTUnwrap(vm.session.document.bodies.first?.brep)
        XCTAssertEqual(OCCTKernel.volume(brep), volume(90), accuracy: volume(90) * 1e-3)
    }

    func testCancellingAWaitingDoneKeepsTheTool() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveAngle(90)
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit)
        vm.cancelRevolveCommit()
        XCTAssertFalse(vm.isComputingRevolveCommit)
        waitUntil("exact 90 lands") { self.showsExact(vm, 90) }
        XCTAssertTrue(vm.session.document.bodies.isEmpty, "nothing committed")
        vm.setRevolveAngle(120)
        XCTAssertEqual(vm.toolContext?.angle, 120, "the angle moves again")
    }

    /// The square revolved about its own left side: a full cylinder.
    func testARectangleSideIsAnAxis() throws {
        let vm = try armed()
        vm.reopenRevolveAxisPick()
        vm.handle(.tap(ray: ray(u: 5, v: 3)))
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.revolveAxisLabel, L("Sketch line"))
        XCTAssertEqual(vm.revolveHandleState?.radius ?? 0, 5, accuracy: 1e-9)
        waitUntil("exact 360 about the side") { self.showsExact(vm, 360) }
        let brep = try XCTUnwrap(vm.toolContext?.preview?.brep)
        let cylinder = Double.pi * 100 * 10
        XCTAssertEqual(OCCTKernel.volume(brep), cylinder, accuracy: cylinder * 1e-3)
    }

    func testANegativeAngleCommits() throws {
        let vm = try armed()
        vm.setRevolveAngle(-90)
        XCTAssertEqual(vm.toolContext?.angle, -90)
        waitUntil("exact -90 lands") { self.showsExact(vm, -90) }
        vm.commitTool()
        waitUntil("committed") {
            vm.toolContext == nil && vm.session.document.bodies.count == 1 && !vm.session.isRebuildPending
        }
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(body.brep)), volume(90), accuracy: volume(90) * 1e-3)
        guard case let .revolve(_, _, _, angle, _)? = vm.session.document.features.nodes.last?.kind else {
            return XCTFail("a revolve feature is recorded")
        }
        XCTAssertEqual(angle.value, -90)
    }

    func testCancelLeavesNothingBehind() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveAngle(90)
        XCTAssertFalse(vm.revolvePreviewJobs.isIdle)
        vm.cancelTool()
        XCTAssertNil(vm.toolContext)
        XCTAssertNil(vm.approximateRevolvePreview)
        XCTAssertNil(vm.revolvePlanCache)
        XCTAssertNil(vm.revolveExact)
        XCTAssertNil(vm.revolveHandleState)
        XCTAssertNil(vm.revolveInvalidReason)
        waitUntil("the running job finishes") { EditorViewModel.RevolvePreviewDebug.jobsInFlight == 0 }
        // Let the main actor run the job's landing.
        waitUntil("idle") { vm.revolvePreviewJobs.isIdle }
        XCTAssertNil(vm.revolveExact, "its late result is dropped")
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
        XCTAssertNil(vm.scene.bodies.first { $0.id == vm.toolPreviewID })
    }

    func testRepickAndCancelledRepick() throws {
        let vm = try armed()
        vm.setRevolveAngle(90)
        waitUntil("exact 90 lands") { self.showsExact(vm, 90) }

        // The chip's x, then cancel: the revolve as it was.
        vm.reopenRevolveAxisPick()
        XCTAssertEqual(vm.mode, .pickingRevolveAxis)
        XCTAssertNil(vm.revolveHandleState, "no ring while picking")
        XCTAssertNil(vm.revolvePreviewDrawable, "the old solid doesn't cover the lines")
        vm.cancelRevolveAxisPick()
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertTrue(showsExact(vm, 90))

        // A line whose extension crosses the profile: say so, stay picking.
        vm.reopenRevolveAxisPick()
        vm.handle(.tap(ray: ray(u: 10, v: -4)))
        XCTAssertEqual(vm.mode, .pickingRevolveAxis)
        XCTAssertNotNil(vm.notice)
        XCTAssertNil(vm.errorMessage, "a hint in the pill, not an alert")
        // A miss does nothing.
        vm.notice = nil
        vm.handle(.tap(ray: ray(u: 30, v: 30)))
        XCTAssertEqual(vm.mode, .pickingRevolveAxis)
        XCTAssertNil(vm.notice)

        // A new axis starts again at a full turn.
        vm.handle(.tap(ray: ray(u: 20, v: 5)))
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertEqual(vm.revolveHandleState?.radius ?? 0, 10, accuracy: 1e-9)
        XCTAssertEqual(vm.revolveAxisLabel, L("Sketch line"))
        waitUntil("exact 360 about the new axis") { self.showsExact(vm, 360) }
        // Same square, centroid 10 from u = 20: the same volume, elsewhere.
        let box = try XCTUnwrap(vm.toolContext?.preview?.render.localAABB)
        XCTAssertEqual(Double(box.max.x), 35, accuracy: 0.05)
    }

    func testStepperLandsOnMultiplesOfFiveAndSkipsZero() {
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(360, up: true), 360)
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(360, up: false), 355)
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(5, up: false), -5)
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(-5, up: true), 5)
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(12.5, up: true), 15)
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(12.5, up: false), 10)
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(-360, up: false), -360)
    }
    #endif
}
