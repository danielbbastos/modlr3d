//
//  RevolvePreviewTests.swift
//  modlr3dTests
//
//  Revolve's live preview and ring drag (in the style of
//  `ApproximateShellDragTests`): the mesh per drag tick with no kernel job,
//  one exact build on a pause, the exact body on release, stale results
//  dropped, an invalid angle held and snapped back, Done waiting for the
//  exact build off the main actor, negative angles, cancel, and the axis
//  re-pick; then the same for the elevation arrow, which makes a coil.
//

import XCTest
import SwiftData
import simd
import Euclid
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
        EditorViewModel.TouchSearchDebug.reset()
        OCCTKernel.debugRenderDeadline = 0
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
    /// `section` holds the point (10, 5).
    private func armed(section: SketchEntity = .rect(id: UUID(), min: SIMD2(5, 0), max: SIMD2(15, 10)))
        throws -> EditorViewModel {
        let vm = try makeViewModel()
        let sketch = Sketch(name: "S", plane: .ground, entities: [
            section,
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

    private func showsExact(_ vm: EditorViewModel, _ angle: Double, elevation: Double) -> Bool {
        showsExact(vm, angle) && vm.toolContext?.elevation == elevation
            && vm.revolveExact?.input.elevation == elevation
    }

    /// A side-on ray onto the axis at `height` along it from the ring centre.
    private func liftRay(_ vm: EditorViewModel, _ height: Double) throws -> Ray {
        let handle = try XCTUnwrap(vm.revolveHandleState)
        let side = simd_cross(handle.axis, handle.radial)
        let p = handle.center + handle.axis * height
        let o = p + side * 50
        return Ray(origin: SIMD3<Float>(Float(o.x), Float(o.y), Float(o.z)),
                   direction: SIMD3<Float>(Float(-side.x), Float(-side.y), Float(-side.z)))
    }

    private func committedRevolve(_ vm: EditorViewModel) -> (angle: Double, elevation: Double?)? {
        guard case let .revolve(_, _, _, angle, _, elevation)? = vm.session.document.features.nodes.last?.kind
        else { return nil }
        return (angle.value, elevation?.value)
    }

    private func waitCommitted(_ vm: EditorViewModel) {
        waitUntil("committed") {
            vm.toolContext == nil && vm.session.document.bodies.count == 1 && !vm.session.isRebuildPending
        }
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
        guard case let .revolve(_, _, _, angle, _, _)? = vm.session.document.features.nodes.last?.kind else {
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
    // MARK: Elevation

    func testOpensFlatWithZeroElevation() throws {
        let vm = try armed()
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        XCTAssertEqual(vm.revolveExact?.input.elevation, 0)
        let handle = try XCTUnwrap(vm.revolveHandleState)
        XCTAssertEqual(handle.elevation, 0)
        XCTAssertEqual(handle.activeHandle, .angle)
        XCTAssertEqual(simd_distance(handle.liftPoint, handle.center), 0, accuracy: 1e-12)
        XCTAssertEqual(vm.revolveElevationLabel, AppSettings.shared.unit.compactLengthString(fromMM: 0))
    }

    func testAnElevationDragRunsNoKernelPerTickAndReleaseShowsTheCoil() throws {
        EditorViewModel.approxPauseDelay = 10
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.reset()
        XCTAssertTrue(vm.beginRevolveLiftDrag(ray: try liftRay(vm, 0)))
        XCTAssertTrue(vm.isDraggingRevolve)
        XCTAssertEqual(vm.revolveActiveHandle, .elevation)
        for h in [15.0, 20, 30] {
            vm.updateRevolveLiftDrag(ray: try liftRay(vm, h), screenAlong: 0)
        }
        XCTAssertEqual(vm.toolContext?.elevation, 30)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.all, 0, "no kernel per tick")
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.meshBuilds, 3)
        XCTAssertEqual(vm.approximateRevolvePreview?.elevation, 30)
        let handle = try XCTUnwrap(vm.revolveHandleState)
        XCTAssertEqual(handle.activeHandle, .elevation)
        XCTAssertEqual(simd_distance(handle.liftPoint, handle.center + handle.axis * 30), 0, accuracy: 1e-9)
        XCTAssertGreaterThan(simd_dot(handle.axisEnd - handle.center, handle.axis), 30,
                             "the axis line reaches past the lifted arrow")

        EditorViewModel.approxPauseDelay = 0.05
        vm.updateRevolveLiftDrag(ray: try liftRay(vm, 31), screenAlong: 0)
        waitUntil("the pause build lands") {
            vm.revolvePreviewJobs.isIdle && vm.revolveExact?.input.elevation == 31
        }
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.all, 1, "a pause validates once")
        XCTAssertEqual(EditorViewModel.RevolvePreviewDebug.counts.main, 0)
        XCTAssertEqual(vm.approximateRevolvePreview?.elevation, 31, "the mesh stays while the finger is down")

        vm.endRevolveLiftDrag()
        XCTAssertFalse(vm.isDraggingRevolve)
        XCTAssertTrue(showsExact(vm, 360, elevation: 31))
        let brep = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertTrue(OCCTKernel.isKnownValid(brep))
        XCTAssertEqual(OCCTKernel.volume(brep), volume(360), accuracy: volume(360) * 1e-3)
    }

    func testTooSmallAnElevationIsHeldRedAndReleaseSnapsBack() throws {
        EditorViewModel.approxPauseDelay = 10
        let vm = try armed()
        XCTAssertTrue(vm.beginRevolveLiftDrag(ray: try liftRay(vm, 0)))
        vm.updateRevolveLiftDrag(ray: try liftRay(vm, 20), screenAlong: 0)
        XCTAssertNil(vm.revolveInvalidReason)
        vm.updateRevolveLiftDrag(ray: try liftRay(vm, 5), screenAlong: 0)
        XCTAssertEqual(vm.toolContext?.elevation, 5)
        XCTAssertEqual(vm.revolveHandleState?.isValid, false, "red handles")
        XCTAssertEqual(vm.revolveInvalidReason, RevolveValidity.message(.selfOverlap))
        XCTAssertEqual(vm.approximateRevolvePreview?.elevation, 20, "the last good solid stays")
        vm.endRevolveLiftDrag()
        XCTAssertEqual(vm.toolContext?.elevation, 20, "back to the last good pair")
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertNil(vm.revolveInvalidReason)
        waitUntil("exact 360 / 20 lands") { self.showsExact(vm, 360, elevation: 20) }
    }

    func testACoilPastAFullTurnCommitsAngleAndElevation() throws {
        let vm = try armed()
        vm.setRevolveElevation(30)
        vm.setRevolveAngle(720)
        XCTAssertEqual(vm.toolContext?.angle, 720, "elevated: past a full turn")
        waitUntil("exact 720 / 30 lands") { self.showsExact(vm, 720, elevation: 30) }
        vm.commitTool()
        waitCommitted(vm)
        XCTAssertEqual(vm.session.document.bodies.count, 1)
        let brep = try XCTUnwrap(vm.session.document.bodies.first?.brep, "one exact B-rep body")
        XCTAssertEqual(OCCTKernel.volume(brep), volume(720), accuracy: volume(720) * 1e-3)
        let recorded = try XCTUnwrap(committedRevolve(vm))
        XCTAssertEqual(recorded.angle, 720)
        XCTAssertEqual(recorded.elevation, 30)
    }

    func testAFlatCommitRecordsNoElevation() throws {
        let vm = try armed()
        vm.commitTool()
        waitCommitted(vm)
        XCTAssertNil(try XCTUnwrap(committedRevolve(vm)).elevation)
    }

    func testElevationBackToZeroClampsTheAngle() throws {
        let vm = try armed()
        vm.setRevolveElevation(30)
        vm.setRevolveAngle(720)
        vm.setRevolveElevation(0)
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        vm.setRevolveAngle(-900)
        XCTAssertEqual(vm.toolContext?.angle, -360, "flat: a full turn at most")
    }

    func testAProfileSideAsAxisRefusesElevation() throws {
        let vm = try armed()
        vm.reopenRevolveAxisPick()
        vm.handle(.tap(ray: ray(u: 5, v: 3)))
        XCTAssertEqual(vm.mode, .extruding)
        vm.setRevolveElevation(20)
        XCTAssertEqual(vm.revolveInvalidReason, RevolveValidity.message(.touchesAxis))
        XCTAssertEqual(vm.revolveHandleState?.isValid, false)
        vm.commitTool()
        XCTAssertNotNil(vm.toolContext, "stays in the tool")
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
    }

    func testNegativeAngleAndElevation() throws {
        let vm = try armed()
        vm.setRevolveAngle(-360)
        vm.setRevolveElevation(-20)
        waitUntil("exact -360 / -20 lands") { self.showsExact(vm, -360, elevation: -20) }
        let brep = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertTrue(OCCTKernel.isKnownValid(brep))
        XCTAssertEqual(OCCTKernel.volume(brep), volume(360), accuracy: volume(360) * 1e-3)
    }

    func testAStaleResultForAnotherElevationIsDropped() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveElevation(20)
        vm.setRevolveElevation(25)
        XCTAssertEqual(vm.approximateRevolvePreview?.elevation, 25)
        waitUntil("the 20 build lands") { vm.revolveExact?.input.elevation == 20 }
        XCTAssertNil(vm.toolContext?.preview, "a result for 20 never stands for 25")
        XCTAssertEqual(vm.approximateRevolvePreview?.elevation, 25, "the mesh stays")
        waitUntil("exact 360 / 25 lands") { self.showsExact(vm, 360, elevation: 25) }
    }

    func testTypedElevationPillCommits() throws {
        let vm = try armed()
        vm.beginRevolveAngleEdit()
        vm.beginRevolveElevationEdit()
        XCTAssertTrue(vm.editingRevolveElevation)
        XCTAssertFalse(vm.editingRevolveAngle, "one pill edits at a time")
        vm.commitRevolveElevationEdit("10+10")
        XCTAssertFalse(vm.editingRevolveElevation)
        let expected = AppSettings.shared.unit.mm(fromDisplay: 20)
        waitCommitted(vm)
        let recorded = try XCTUnwrap(committedRevolve(vm))
        XCTAssertEqual(try XCTUnwrap(recorded.elevation), expected, accuracy: 1e-9)
    }

    func testUnreadableElevationSaysSo() throws {
        let vm = try armed()
        vm.beginRevolveElevationEdit()
        vm.commitRevolveElevationEdit("abc")
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertEqual(vm.toolContext?.elevation, 0)
    }

    func testTheElevationIsFixedWhileADoneWaits() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveElevation(20)
        vm.beginRevolveElevationEdit()
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit)
        XCTAssertFalse(vm.editingRevolveElevation, "an open field closes")
        vm.beginRevolveElevationEdit()
        XCTAssertFalse(vm.editingRevolveElevation)
        vm.setRevolveElevation(40)
        vm.stepRevolveElevation(up: true)
        XCTAssertFalse(vm.beginRevolveLiftDrag(ray: try liftRay(vm, 20)))
        XCTAssertEqual(vm.toolContext?.elevation, 20)
        waitCommitted(vm)
        XCTAssertEqual(try XCTUnwrap(committedRevolve(vm)).elevation, 20)
    }

    func testSteppers() throws {
        XCTAssertEqual(EditorViewModel.steppedRevolveElevation(0, up: true, step: 1), 1)
        XCTAssertEqual(EditorViewModel.steppedRevolveElevation(2.5, up: false, step: 1), 2)
        XCTAssertEqual(EditorViewModel.steppedRevolveElevation(1, up: false, step: 1), 0, "0 is allowed")
        XCTAssertEqual(EditorViewModel.steppedRevolveElevation(-1, up: true, step: 1), 0)
        XCTAssertEqual(EditorViewModel.steppedRevolveElevation(12, up: true, step: 10), 20)
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(360, up: true, limit: RevolveValidity.maxDegrees), 365)

        let vm = try armed()
        vm.stepRevolveAngle(up: true)
        XCTAssertEqual(vm.toolContext?.angle, 360, "flat: a full turn at most")
        vm.setRevolveElevation(20)
        vm.stepRevolveAngle(up: true)
        XCTAssertEqual(vm.toolContext?.angle, 365, "elevated: on past a full turn")
        XCTAssertEqual(vm.revolveActiveHandle, .angle)
        vm.stepRevolveElevation(up: false)
        XCTAssertEqual(vm.toolContext?.elevation,
                       EditorViewModel.steppedRevolveElevation(20, up: false, step: vm.dragStepMM))
        XCTAssertEqual(vm.revolveActiveHandle, .elevation)
    }

    func testCancelWithElevationLeavesNothing() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        XCTAssertTrue(vm.beginRevolveLiftDrag(ray: try liftRay(vm, 0)))
        vm.updateRevolveLiftDrag(ray: try liftRay(vm, 20), screenAlong: 0)
        vm.cancelTool()
        XCTAssertNil(vm.toolContext)
        XCTAssertNil(vm.revolveLiftDrag)
        XCTAssertFalse(vm.isDraggingRevolve)
        XCTAssertEqual(vm.revolveActiveHandle, .angle)
        XCTAssertNil(vm.approximateRevolvePreview)
        XCTAssertNil(vm.revolveHandleState)
        waitUntil("idle") { vm.revolvePreviewJobs.isIdle && EditorViewModel.RevolvePreviewDebug.jobsInFlight == 0 }
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
    }

    func testRepickResetsToAFlatFullTurn() throws {
        let vm = try armed()
        vm.setRevolveElevation(20)
        vm.setRevolveAngle(720)
        vm.reopenRevolveAxisPick()
        vm.handle(.tap(ray: ray(u: 20, v: 5)))
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        XCTAssertEqual(vm.revolveActiveHandle, .angle)
        waitUntil("exact 360 / 0 about the new axis") { self.showsExact(vm, 360, elevation: 0) }
    }

    func testDraggingTheElevationAcrossZeroKeepsTheAngle() throws {
        EditorViewModel.approxPauseDelay = 10
        let vm = try armed()
        vm.setRevolveElevation(40)
        // Two turns over 40 mm: 20 mm a turn clears the 10 mm section.
        vm.setRevolveAngle(720)
        XCTAssertTrue(vm.beginRevolveLiftDrag(ray: try liftRay(vm, 40)))
        vm.updateRevolveLiftDrag(ray: try liftRay(vm, 0), screenAlong: 0)
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        XCTAssertEqual(vm.toolContext?.angle, 360, "flat for now: a full turn")
        vm.updateRevolveLiftDrag(ray: try liftRay(vm, -40), screenAlong: 0)
        XCTAssertEqual(vm.toolContext?.elevation, -40)
        XCTAssertEqual(vm.toolContext?.angle, 720, "off 0 again: the grabbed angle")
        vm.endRevolveLiftDrag()
        XCTAssertEqual(vm.toolContext?.angle, 720)
        waitUntil("exact 720 / -40 lands") { self.showsExact(vm, 720, elevation: -40) }

        // Let go at 0: a flat full turn.
        XCTAssertTrue(vm.beginRevolveLiftDrag(ray: try liftRay(vm, -40)))
        vm.updateRevolveLiftDrag(ray: try liftRay(vm, 0), screenAlong: 0)
        vm.endRevolveLiftDrag()
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        XCTAssertEqual(vm.toolContext?.angle, 360)
    }

    /// The options field applies every keystroke: typing "0.5" passes through
    /// 0, which must not cost the coil its turns.
    func testTypingAnElevationThroughZeroKeepsTheTurns() throws {
        let vm = try armed()
        vm.setRevolveElevation(40)
        vm.setRevolveAngle(-1080)
        for typed in [0, 0, -0.0, 50] { vm.setRevolveElevation(typed) }
        XCTAssertEqual(vm.toolContext?.elevation, 50)
        XCTAssertEqual(vm.toolContext?.angle, -1080)
        // An angle set while flat is the one that counts.
        vm.setRevolveElevation(0)
        XCTAssertEqual(vm.toolContext?.angle, -360)
        vm.setRevolveAngle(90)
        vm.setRevolveElevation(50)
        XCTAssertEqual(vm.toolContext?.angle, 90)
    }

    // MARK: Done beside other bodies

    /// A box centred at (x, z) with its base at y = `base`, as a history feature.
    @discardableResult
    private func addBox(_ vm: EditorViewModel, x: Double, z: Double, side: Double = 4, height: Double = 40,
                        base: Double = 0) -> BodyID {
        let body = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(x, base, z)
        vm.session.recordAndRebuild([FeatureNode(
            id: FeatureID(), name: "Box",
            kind: .primitive(spec: .box(width: side, depth: side, height: height), placement: placement),
            outputBodyIDs: [body])], title: "Box") {}
        waitUntil("box") { !vm.session.isRebuildPending && vm.session.document.body(with: body) != nil }
        return body
    }

    private func bodyVolume(_ vm: EditorViewModel, _ id: BodyID) throws -> Double {
        OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: id)?.brep))
    }

    private func waitDone(_ vm: EditorViewModel) {
        waitUntil("done") { vm.toolContext == nil && !vm.session.isRebuildPending }
    }

    func testDoneOverABodyJoinsItWithoutHoldingTheMainActor() throws {
        let vm = try armed()
        let box = addBox(vm, x: 10, z: -5, base: -20)
        vm.setRevolveElevation(40)
        vm.setRevolveAngle(720)
        waitUntil("exact 720 / 40 lands") { self.showsExact(vm, 720, elevation: 40) }
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit, "the overlap is looked for off the main actor")
        XCTAssertNotNil(vm.toolContext)
        vm.setRevolveElevation(60)
        vm.setBooleanOverride(.newBody)
        XCTAssertEqual(vm.toolContext?.elevation, 40, "fixed meanwhile")
        XCTAssertEqual(vm.toolContext?.booleanOverride, .auto, "fixed meanwhile")
        waitDone(vm)
        XCTAssertEqual(vm.session.document.bodies.count, 1)
        let joined = try bodyVolume(vm, box)
        XCTAssertGreaterThan(joined, volume(720) + 100)
        XCTAssertLessThan(joined, volume(720) + 4 * 4 * 40)
        XCTAssertFalse(vm.isComputingRevolveCommit)
    }

    /// A body in the coil's bore is within its bounds but does not meet it.
    func testDoneAroundABodyInTheBoreMakesANewBody() throws {
        let vm = try armed()
        let rod = addBox(vm, x: 0, z: -5, side: 2, height: 2)
        vm.setRevolveElevation(40)
        waitUntil("exact 360 / 40 lands") { self.showsExact(vm, 360, elevation: 40) }
        vm.commitTool()
        waitDone(vm)
        XCTAssertEqual(vm.session.document.bodies.count, 2)
        XCTAssertEqual(try bodyVolume(vm, rod), 8, accuracy: 1e-6)
    }

    /// Flush contact shares no volume: Auto leaves the body alone, Union joins.
    func testFlushContactJoinsOnlyOnAnExplicitUnion() throws {
        for override in [BooleanOverride.auto, .union] {
            let vm = try armed()
            addBox(vm, x: 10, z: 2, height: 4)
            vm.setBooleanOverride(override)
            waitUntil("exact 360 lands") { self.showsExact(vm, 360) }
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(vm.session.document.bodies.count, override == .union ? 1 : 2, "\(override)")
        }
    }

    /// The box's edge x = 15, z = 0 meets the ring's rim at one point: not a
    /// contact a Union joins across.
    func testTouchingTheRimAtAPointDoesNotJoinOnAnExplicitUnion() throws {
        let vm = try armed()
        let beside = addBox(vm, x: 17, z: 2, height: 4, base: -2)
        vm.setBooleanOverride(.union)
        waitUntil("exact 360 lands") { self.showsExact(vm, 360) }
        vm.commitTool()
        waitDone(vm)
        XCTAssertEqual(vm.session.document.bodies.count, 2)
        XCTAssertEqual(try bodyVolume(vm, beside), 64, accuracy: 1e-6)
    }

    func testSubtractCutsEveryBodyItMeetsInOneUndoStep() throws {
        let vm = try armed()
        let a = addBox(vm, x: 10, z: -5), b = addBox(vm, x: -10, z: -5)
        vm.setBooleanOverride(.subtract)
        waitUntil("exact 360 lands") { self.showsExact(vm, 360) }
        vm.commitTool()
        waitDone(vm)
        for id in [a, b] {
            XCTAssertLessThan(try bodyVolume(vm, id), 4 * 4 * 40 - 50)
            XCTAssertGreaterThan(try bodyVolume(vm, id), 100)
        }
        vm.session.undo()
        waitUntil("undone") { !vm.session.isRebuildPending }
        for id in [a, b] { XCTAssertEqual(try bodyVolume(vm, id), 640, accuracy: 1e-6) }
    }

    func testACutThatWouldRemoveABodyWholeChangesNothing() throws {
        let vm = try armed()
        let a = addBox(vm, x: 10, z: -5), inside = addBox(vm, x: -10, z: -5, side: 2, height: 2)
        vm.setBooleanOverride(.subtract)
        waitUntil("exact 360 lands") { self.showsExact(vm, 360) }
        vm.commitTool()
        waitUntil("refused") { vm.errorMessage != nil && !vm.session.isRebuildPending }
        XCTAssertEqual(try bodyVolume(vm, a), 640, accuracy: 1e-6)
        XCTAssertEqual(try bodyVolume(vm, inside), 8, accuracy: 1e-6)
        XCTAssertFalse(vm.session.undoStack.canRedo, "Redo must not apply the refused cut")
        XCTAssertEqual(vm.session.document.features.nodes.count, 2, "only the boxes")
    }

    /// The kernel can't tessellate a round coil this long before its deadline;
    /// that must not cost the preview or the body.
    func testALongRoundCoilBuilds() throws {
        let vm = try armed(section: .circle(id: UUID(), center: SIMD2(10, 5), radius: 2))
        vm.setRevolveElevation(100)
        vm.setRevolveAngle(7200)
        waitUntil("exact 7200 / 100 lands") { self.showsExact(vm, 7200, elevation: 100) }
        XCTAssertNil(vm.revolveInvalidReason)
        vm.commitTool()
        waitDone(vm)
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        let expected = 4 * .pi * 2 * .pi * 10 * 20.0
        XCTAssertEqual(try bodyVolume(vm, body.id), expected, accuracy: expected * 1e-3)
        XCTAssertEqual(KernelOps.volume(of: body.euclidMesh()), expected, accuracy: expected * 0.02)
    }

    /// Joined to a body, a coil too big for the render-quality mesh keeps its
    /// exact solid under a coarser one, and so does whatever is built on it.
    /// A short deadline stands in for the size, so the path is always taken.
    func testABodyTooBigToMeshFinelyStaysExactThroughLaterFeatures() throws {
        let vm = try armed(section: .circle(id: UUID(), center: SIMD2(10, 5), radius: 2))
        let post = addBox(vm, x: 10, z: -5, base: -20)
        vm.setRevolveElevation(25)
        vm.setRevolveAngle(1800)
        waitUntil("exact 1800 / 25 lands") { self.showsExact(vm, 1800, elevation: 25) }
        OCCTKernel.debugRenderDeadline = 0.02
        vm.commitTool()
        waitDone(vm)

        @discardableResult
        func assertExact(_ what: String) throws -> Double {
            let body = try XCTUnwrap(vm.session.document.body(with: post), what)
            XCTAssertEqual(try XCTUnwrap(body.brep, what).meshesCoarse, true, "\(what): took the coarse path")
            let exact = try bodyVolume(vm, post)
            // Coarse facets cut about 2 % off the coil; a hole would show as an open mesh.
            let mesh = body.euclidMesh()
            XCTAssertEqual(KernelOps.volume(of: mesh), exact, accuracy: exact * 0.03, what)
            XCTAssertTrue(mesh.isWatertight, "\(what): the mesh on screen is whole")
            // Edge lines and face numbers read off that same coarse mesh.
            XCTAssertNotNil(body.render.kernelEdgeSegments, what)
            let channel = OCCTKernel.renderMeshFaceChannel(from: try XCTUnwrap(body.brep))
            XCTAssertEqual(channel.count, body.render.triangleCount, what)
            return exact
        }
        let joined = try assertExact("join")
        let owner = try XCTUnwrap(vm.session.document.features.nodes.last).id

        // A 1 x 1 hole, 5 mm up from the post's foot.
        let rect = UUID()
        var plane = SketchPlane.ground
        plane.origin = SIMD3(0, -25, 0)
        let sketch = Sketch(name: "Hole", plane: plane, entities: [
            .rect(id: rect, min: SIMD2(9.5, 4.5), max: SIMD2(10.5, 5.5)),
        ])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        let hole = FeatureNode(
            id: FeatureID(), name: "Hole",
            kind: .extrude(
                profile: ProfileRef(sketchID: sketch.id, entityIDs: [rect], holeEntityIDs: [],
                                    seedPoint: SIMD2(10, 5)),
                plane: PlaneRef(source: .sketch(sketch.id)), distance: Expr(value: 10), symmetric: false,
                boolean: BooleanIntent(op: .subtract, resolvedTargets: [BodyRef(producer: owner, bodyID: post)]),
                extraProfiles: []),
            outputBodyIDs: [post])
        vm.session.recordAndRebuild([hole], title: "Hole") {}
        waitUntil("hole") { !vm.session.isRebuildPending }
        XCTAssertNil(vm.session.lastEvalErrors[hole.id])
        let holed = try assertExact("extrude cut")
        XCTAssertEqual(holed, joined - 5, accuracy: 1e-2)

        // Then a body boolean: a 4 x 4 x 10 block, 5 mm of it past the foot.
        let block = addBox(vm, x: 10, z: -5, height: 10, base: -25)
        let blockNode = try XCTUnwrap(vm.session.document.features.nodes.last).id
        let union = FeatureNode(
            id: FeatureID(), name: "Union",
            kind: .boolean(kind: .union, target: BodyRef(producer: hole.id, bodyID: post),
                           tools: [BodyRef(producer: blockNode, bodyID: block)]),
            outputBodyIDs: [post])
        vm.session.recordAndRebuild([union], title: "Union") {}
        waitUntil("union") { !vm.session.isRebuildPending }
        XCTAssertNil(vm.session.lastEvalErrors[union.id])
        XCTAssertEqual(try assertExact("union"), joined + 80, accuracy: 1e-2)
    }

    func testCancellingTheOverlapSearchKeepsTheTool() throws {
        let vm = try armed()
        addBox(vm, x: 10, z: -5)
        waitUntil("exact 360 lands") { self.showsExact(vm, 360) }
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit)
        vm.cancelRevolveCommit()
        XCTAssertFalse(vm.isComputingRevolveCommit)
        // Nothing else changes until the search is over, so only the cancel
        // can stop its result.
        waitUntil("the search ends") { EditorViewModel.TouchSearchDebug.searchesEnded == 1 }
        XCTAssertFalse(vm.session.isRebuildPending)
        XCTAssertNotNil(vm.toolContext, "the tool stays")
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.session.document.features.nodes.count, 1, "nothing committed")
        vm.setRevolveAngle(90)
        waitUntil("exact 90 lands") { self.showsExact(vm, 90) }
        XCTAssertEqual(vm.session.document.bodies.count, 1, "nothing committed")
        vm.commitTool()
        waitDone(vm)
    }

    // MARK: Pitch and turns

    /// 2 turns over 40 mm: a pitch of 20.
    private func twoTurnCoil() throws -> EditorViewModel {
        let vm = try armed()
        vm.setRevolveElevation(40)
        vm.setRevolveAngle(720)
        XCTAssertEqual(vm.revolveTurns, 2)
        XCTAssertEqual(try XCTUnwrap(vm.revolvePitch), 20, accuracy: 1e-9)
        return vm
    }

    func testTurnsKeepThePitchAndPitchKeepsTheTurns() throws {
        let vm = try twoTurnCoil()
        vm.setRevolveTurns(3)
        XCTAssertEqual(vm.toolContext?.angle, 1080)
        XCTAssertEqual(vm.toolContext?.elevation, 60)
        XCTAssertEqual(vm.revolveActiveHandle, .angle)
        XCTAssertNotNil(vm.approximateRevolvePreview, "one refresh for both values")
        XCTAssertEqual(vm.approximateRevolvePreview?.angle, 1080)
        XCTAssertEqual(vm.approximateRevolvePreview?.elevation, 60)
        vm.setRevolvePitch(25)
        XCTAssertEqual(vm.toolContext?.angle, 1080)
        XCTAssertEqual(vm.toolContext?.elevation, 75)
        XCTAssertEqual(vm.revolveActiveHandle, .elevation)
        vm.setRevolveTurns(.nan)
        vm.setRevolvePitch(.infinity)
        XCTAssertEqual(vm.toolContext?.angle, 1080, "non-finite is ignored")
        XCTAssertEqual(vm.toolContext?.elevation, 75)
    }

    /// Typing "0.5" turns passes through 0, where no pitch can be held by
    /// the angle and elevation.
    func testTypingTurnsThroughZeroKeepsThePitch() throws {
        let vm = try twoTurnCoil()
        vm.setRevolveTurns(0)
        XCTAssertEqual(vm.toolContext?.angle, 0)
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        XCTAssertEqual(vm.revolvePitch, 20, "held")
        vm.setRevolveTurns(0.5)
        XCTAssertEqual(vm.toolContext?.angle, 180)
        XCTAssertEqual(vm.toolContext?.elevation, 10)
        XCTAssertNil(vm.revolveHeldPitch)
        // A pitch typed at 0 turns is held too.
        vm.setRevolveTurns(0)
        vm.setRevolvePitch(8)
        XCTAssertEqual(vm.revolvePitch, 8)
        vm.setRevolveTurns(2)
        XCTAssertEqual(vm.toolContext?.elevation, 16)
        // Set any other way, the held pitch is gone.
        vm.setRevolveTurns(0)
        XCTAssertNotNil(vm.revolveHeldPitch)
        vm.setRevolveElevation(5)
        XCTAssertNil(vm.revolveHeldPitch)
        vm.setRevolveTurns(0)
        vm.setRevolveAngle(90)
        XCTAssertNil(vm.revolveHeldPitch)
        vm.setRevolveTurns(0)
        XCTAssertTrue(vm.beginRevolveDrag(ray: try ringRay(vm, 0)))
        vm.endRevolveDrag()
        XCTAssertNil(vm.revolveHeldPitch)
    }

    /// Typing pitch "0.5" passes through 0, which goes flat and clamps the
    /// angle; the next pitch rides the turns from before, not the clamp.
    func testTypingPitchThroughZeroKeepsTheTurns() throws {
        let vm = try armed()
        vm.setRevolveElevation(200)
        vm.setRevolveAngle(3600)
        vm.setRevolvePitch(0)
        XCTAssertEqual(vm.toolContext?.angle, 360, "flat: a full turn")
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        vm.setRevolvePitch(0.5)
        XCTAssertEqual(vm.toolContext?.angle, 3600)
        XCTAssertEqual(vm.toolContext?.elevation, 5)
        // Turns set while flat are the ones that count.
        vm.setRevolvePitch(0)
        vm.setRevolveTurns(0.5)
        XCTAssertEqual(vm.toolContext?.angle, 180)
        XCTAssertNil(vm.revolveAngleBeforeFlat)
        vm.setRevolvePitch(4)
        XCTAssertEqual(vm.toolContext?.angle, 180)
        XCTAssertEqual(vm.toolContext?.elevation, 2)
    }

    func testTurnsClampAndThePitchHolds() throws {
        let vm = try armed()
        vm.setRevolvePitch(2)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertEqual(vm.toolContext?.elevation, 2)
        vm.setRevolveTurns(150)
        XCTAssertEqual(vm.toolContext?.angle, RevolveValidity.maxDegrees)
        XCTAssertEqual(vm.toolContext?.elevation, 200)
        XCTAssertEqual(try XCTUnwrap(vm.revolvePitch), 2, accuracy: 1e-9)
        // Flat, the turns clamp to one either way, as the Angle row does.
        vm.setRevolvePitch(0)
        vm.setRevolveTurns(5)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        vm.setRevolveTurns(-5)
        XCTAssertEqual(vm.toolContext?.angle, -360)
    }

    /// Turns first, then the pitch: the turns wait while the revolve is flat.
    func testTurnsTypedWhileFlatWaitForThePitch() throws {
        let vm = try armed()
        vm.setRevolveTurns(5)
        XCTAssertEqual(vm.toolContext?.angle, 360, "flat: one turn at most")
        vm.setRevolvePitch(20)
        XCTAssertEqual(vm.toolContext?.angle, 1800)
        XCTAssertEqual(vm.toolContext?.elevation, 100)
        vm.setRevolvePitch(0)
        vm.setRevolveTurns(-500)
        vm.setRevolvePitch(2)
        XCTAssertEqual(vm.toolContext?.angle, -RevolveValidity.maxDegrees, "clamped to the most turns")
        XCTAssertEqual(vm.toolContext?.elevation, 200)
        // A turn or less needs no pitch, so nothing waits.
        vm.setRevolvePitch(0)
        vm.setRevolveTurns(5)
        vm.setRevolveTurns(1)
        vm.setRevolvePitch(20)
        XCTAssertEqual(vm.toolContext?.angle, 360)
    }

    /// The field sets only a value that differs from the one it shows, so the
    /// turns row must show the waiting turns for typing 1 to take them back.
    func testWaitingTurnsAreShownAndCanBeTakenBack() throws {
        let vm = try armed()
        vm.revolveEntry = .turns
        func type(_ turns: Double) { if turns != vm.revolveTurns { vm.setRevolveTurns(turns) } }
        type(5)
        XCTAssertEqual(vm.revolveTurns, 5)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        type(1)
        XCTAssertEqual(vm.revolveTurns, 1)
        vm.setRevolvePitch(20)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertEqual(vm.toolContext?.elevation, 20)
        // The steppers go on from the waiting turns.
        vm.setRevolvePitch(0)
        type(5)
        vm.stepRevolveTurns(up: true)
        XCTAssertEqual(vm.revolveTurns, 6)
        vm.stepRevolveTurns(up: false)
        XCTAssertEqual(vm.revolveTurns, 5)
        // The Angle row can't show them, so switching drops them.
        vm.revolveEntry = .angle
        XCTAssertEqual(vm.revolveTurns, 1)
        vm.setRevolveElevation(20)
        XCTAssertEqual(vm.toolContext?.angle, 360)
    }

    /// Unlike turns typed while flat, a coil's own turns come back after a
    /// switch, whichever row flattened it.
    func testSwitchingTheEntryKeepsAFlattenedCoilsTurns() throws {
        let vm = try twoTurnCoil()
        vm.setRevolveElevation(0)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        vm.revolveEntry = vm.revolveEntry == .angle ? .turns : .angle
        XCTAssertEqual(vm.revolveTurns, 2)
        vm.setRevolvePitch(20)
        XCTAssertEqual(vm.toolContext?.angle, 720)
        XCTAssertEqual(vm.toolContext?.elevation, 40)

        // Turns typed at a pitch belong to the coil, not to the wait.
        vm.revolveEntry = .turns
        vm.setRevolveTurns(3)
        vm.setRevolvePitch(0)
        vm.revolveEntry = .angle
        vm.setRevolveElevation(60)
        XCTAssertEqual(vm.toolContext?.angle, 1080)
        XCTAssertEqual(vm.toolContext?.elevation, 60)
    }

    /// An angle left at 0 has no pitch of its own: Turns takes the one from
    /// before, and an elevation set at 0 counts as one turn's rise.
    func testTurnsAfterAZeroAngleKeepTheRise() throws {
        let vm = try twoTurnCoil()
        vm.setRevolveAngle(0)
        XCTAssertEqual(vm.toolContext?.elevation, 40)
        XCTAssertEqual(try XCTUnwrap(vm.revolvePitch), 20, accuracy: 1e-9)
        vm.setRevolveTurns(3)
        XCTAssertEqual(vm.toolContext?.angle, 1080)
        XCTAssertEqual(try XCTUnwrap(vm.toolContext?.elevation), 60, accuracy: 1e-9)
        vm.setRevolveAngle(0)
        vm.setRevolveElevation(30)
        vm.setRevolveTurns(2)
        XCTAssertEqual(vm.toolContext?.angle, 720)
        XCTAssertEqual(vm.toolContext?.elevation, 60)
    }

    func testNegativeTurnsAndPitch() throws {
        let vm = try twoTurnCoil()
        vm.setRevolveTurns(-2)
        XCTAssertEqual(vm.toolContext?.angle, -720)
        XCTAssertEqual(vm.toolContext?.elevation, 40, "the other way, still rising")
        XCTAssertEqual(vm.revolveTurns, -2)
        XCTAssertEqual(try XCTUnwrap(vm.revolvePitch), 20, accuracy: 1e-9)
        vm.setRevolvePitch(-10)
        XCTAssertEqual(vm.toolContext?.angle, -720)
        XCTAssertEqual(vm.toolContext?.elevation, -20)
    }

    func testPitchAndTurnsSteppers() throws {
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(2.5, up: true, limit: 100, step: 1), 3)
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(1, up: false, limit: 100, step: 1), -1, "skips 0")
        XCTAssertEqual(EditorViewModel.steppedRevolveAngle(100, up: true, limit: 100, step: 1), 100)

        let vm = try twoTurnCoil()
        vm.stepRevolveTurns(up: true)
        XCTAssertEqual(vm.toolContext?.angle, 1080)
        XCTAssertEqual(vm.toolContext?.elevation, 60)
        XCTAssertEqual(vm.revolveActiveHandle, .angle)
        vm.stepRevolvePitch(up: false)
        let pitch = EditorViewModel.steppedRevolveElevation(20, up: false, step: vm.dragStepMM)
        XCTAssertEqual(try XCTUnwrap(vm.toolContext?.elevation), pitch * 3, accuracy: 1e-9)
        XCTAssertEqual(vm.toolContext?.angle, 1080)
        XCTAssertEqual(vm.revolveActiveHandle, .elevation)
        // Flat: one turn at most.
        vm.setRevolvePitch(0)
        vm.setRevolveTurns(1)
        vm.stepRevolveTurns(up: true)
        XCTAssertEqual(vm.toolContext?.angle, 360)
    }

    func testPitchAndTurnsAreFixedWhileADoneWaits() throws {
        let vm = try armed()
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveElevation(20)
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit)
        vm.setRevolveTurns(3)
        vm.setRevolvePitch(5)
        vm.stepRevolveTurns(up: true)
        vm.stepRevolvePitch(up: true)
        XCTAssertEqual(vm.toolContext?.angle, 360)
        XCTAssertEqual(vm.toolContext?.elevation, 20)
        waitCommitted(vm)
        let committed = try XCTUnwrap(committedRevolve(vm))
        XCTAssertEqual(committed.angle, 360)
        XCTAssertEqual(committed.elevation, 20)
    }

    func testTheEntryOutlivesAnAxisRepickAndTheTool() throws {
        let vm = try armed()
        vm.revolveEntry = .turns
        vm.reopenRevolveAxisPick()
        vm.handle(.tap(ray: ray(u: 20, v: 5)))
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.revolveEntry, .turns)
        vm.cancelTool()
        XCTAssertEqual(vm.revolveEntry, .turns)
    }

    /// Pitch 2, 10 turns: stored as angle 3600 and elevation 20. The 1 mm
    /// section clears the 2 mm pitch.
    func testACoilEnteredAsPitchAndTurnsCommitsAngleAndElevation() throws {
        let vm = try armed(section: .circle(id: UUID(), center: SIMD2(10, 5), radius: 0.5))
        vm.revolveEntry = .turns
        vm.setRevolvePitch(2)
        vm.setRevolveTurns(10)
        XCTAssertEqual(vm.toolContext?.angle, 3600)
        XCTAssertEqual(vm.toolContext?.elevation, 20)
        waitUntil("exact 3600 / 20 lands") { self.showsExact(vm, 3600, elevation: 20) }
        XCTAssertNil(vm.revolveInvalidReason)
        vm.commitTool()
        waitDone(vm)
        let committed = try XCTUnwrap(committedRevolve(vm))
        XCTAssertEqual(committed.angle, 3600)
        XCTAssertEqual(committed.elevation, 20)
    }
    #endif
}
