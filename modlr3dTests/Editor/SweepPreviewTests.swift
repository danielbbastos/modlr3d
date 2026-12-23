//
//  SweepPreviewTests.swift
//  modlr3dTests
//
//  The Sweep tool's live flow (in the style of `RevolvePreviewTests`): the
//  path is tapped piece by piece with the sweep showing as it grows, the mesh
//  per twist tick with no kernel job, one exact build on a pause, the exact
//  body on release, stale results dropped, Done waiting off the main actor,
//  the Result kinds, and the settings edited again from History.
//

import Euclid
import SwiftData
import XCTest
import simd
@testable import modlr3d

@MainActor
final class SweepPreviewTests: XCTestCase {

    private static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        waitUntil("in-flight sweep jobs finish") { EditorViewModel.SweepPreviewDebug.jobsInFlight == 0 }
        EditorViewModel.approxPauseDelay = 0.2
        EditorViewModel.SweepPreviewDebug.reset()
        EditorViewModel.TouchSearchDebug.reset()
        #endif
        super.tearDown()
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ done: @escaping () -> Bool) {
        let landed = expectation(description: what)
        func poll() {
            if done() { landed.fulfill() } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }
        poll()
        wait(for: [landed], timeout: timeout)
    }

    private let first = UUID(), second = UUID(), loose = UUID()

    /// Down onto the ground at sketch (u, v).
    private func groundRay(_ u: Double, _ v: Double) -> Ray {
        Ray(origin: SIMD3(Float(u), 60, Float(-v)), direction: SIMD3(0, -1, 0))
    }

    /// Along -Z onto the wall sketch at (u, v): world X and Y.
    private func wallRay(_ u: Double, _ v: Double) -> Ray {
        Ray(origin: SIMD3(Float(u), Float(v), 60), direction: SIMD3(0, 0, -1))
    }

    /// Two 2 x 2 squares on the ground at the origin and at u = 30, and on a
    /// wall a path up 10 and across 10, with a loose line far off. Sweep is
    /// armed on the first square.
    private func armed() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Sweep Preview")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        let wall = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        vm.session.perform(AddSketchCommand(sketch: Sketch(name: "P", plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(-1, -1), max: SIMD2(1, 1)),
            .rect(id: UUID(), min: SIMD2(29, -1), max: SIMD2(31, 1)),
        ])))
        vm.session.perform(AddSketchCommand(sketch: Sketch(name: "W", plane: wall, entities: [
            .line(id: first, a: SIMD2(0, 0), b: SIMD2(0, 10)),
            .line(id: second, a: SIMD2(0, 10), b: SIMD2(10, 10)),
            .line(id: loose, a: SIMD2(40, 20), b: SIMD2(50, 20)),
        ])))
        vm.startExtrude(with: try XCTUnwrap(vm.profileHit(ray: groundRay(0, 0))))
        vm.beginSweepPathPick()
        XCTAssertEqual(vm.mode, .pickingSweepPath)
        return vm
    }

    private func showsExact(_ vm: EditorViewModel) -> Bool {
        vm.sweepPreviewJobs.isIdle && vm.sweepPreview.mesh == nil && vm.toolContext?.preview?.brep != nil
            && vm.sweepPreview.exact?.input == vm.currentSweepInput
    }

    private func exactVolume(_ vm: EditorViewModel, file: StaticString = #filePath, line: UInt = #line) throws -> Double {
        waitUntil("the exact sweep lands") { self.showsExact(vm) }
        return OCCTKernel.volume(try XCTUnwrap(vm.toolContext?.preview?.brep, file: file, line: line))
    }

    private func waitCommitted(_ vm: EditorViewModel, bodies: Int = 1) {
        waitUntil("committed") {
            vm.toolContext == nil && vm.session.document.bodies.count == bodies && !vm.session.isRebuildPending
        }
    }

    private func ringRay(_ vm: EditorViewModel, _ degrees: Double) throws -> Ray {
        let handle = try XCTUnwrap(vm.sweepHandleState)
        let p = handle.point(atDegrees: degrees) - handle.axis * 30
        return Ray(origin: SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z)),
                   direction: SIMD3<Float>(Float(handle.axis.x), Float(handle.axis.y), Float(handle.axis.z)))
    }

    #if DEBUG
    // MARK: Path

    func testTheSweepGrowsWithThePath() throws {
        let vm = try armed()
        XCTAssertNil(vm.sweepPreviewDrawable, "nothing before a path")
        XCTAssertNil(vm.sweepHandleState)
        vm.handle(.tap(ray: wallRay(0, 5)))
        XCTAssertNotNil(vm.sweepPreview.mesh, "the mesh shows at once")
        XCTAssertNotNil(vm.sweepHandleState)
        XCTAssertEqual(try exactVolume(vm), 40, accuracy: 0.01)
        vm.handle(.tap(ray: wallRay(5, 10)))
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, [first, second])
        XCTAssertEqual(try exactVolume(vm), 80, accuracy: 0.01)
        XCTAssertEqual(vm.mode, .pickingSweepPath, "the path stays open to changes")
        XCTAssertEqual(EditorViewModel.SweepPreviewDebug.counts.main, 0, "nothing built on main")
    }

    func testTappingAPieceAgainTakesItOff() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.handle(.tap(ray: wallRay(5, 10)))
        vm.handle(.tap(ray: wallRay(5, 10)))
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, [first])
        XCTAssertEqual(try exactVolume(vm), 40, accuracy: 0.01)
        vm.clearSweepPath()
        XCTAssertEqual(vm.toolOutline?.sweepPathCount, 0)
        XCTAssertNil(vm.sweepPreviewDrawable)
        XCTAssertNil(vm.sweepInvalidReason)
    }

    func testAPieceThatDoesNotConnectIsRefused() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.handle(.tap(ray: wallRay(45, 20)))
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, [first])
        XCTAssertNotNil(vm.errorMessage)
    }

    func testAnotherProfileKeepsThePathAndSettings() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.setSweepScale(2)
        vm.toggleSweepProfilePick()
        vm.handle(.tap(ray: groundRay(30, 0)))
        XCTAssertFalse(vm.sweepPicksProfile)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, [first])
        XCTAssertEqual(vm.toolContext?.sweepDesign?.scale.value, 2)
        XCTAssertEqual(vm.toolContext?.profile.centroid.x ?? 0, 30, accuracy: 1e-6)
        XCTAssertEqual(try exactVolume(vm), 40 * 7 / 3.0, accuracy: 0.05)
    }

    func testCancelGoesBackToExtrudeAndLeavesNothing() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.cancelToolFromPill()
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertNotNil(vm.toolContext?.distance)
        XCTAssertNil(vm.sweepPreview.mesh)
        waitUntil("the dropped job ends") { vm.sweepPreviewJobs.isIdle }
        XCTAssertNil(vm.sweepPreview.exact, "its result goes nowhere")
        XCTAssertNil(vm.sweepPreviewDrawable)
    }

    // MARK: Twist

    func testATwistDragRunsNoKernelAndAPauseValidatesOnce() throws {
        EditorViewModel.approxPauseDelay = 10
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        _ = try exactVolume(vm)
        EditorViewModel.SweepPreviewDebug.reset()
        XCTAssertTrue(vm.beginSweepTwistDrag(ray: try ringRay(vm, 0)))
        for degrees in stride(from: 15.0, through: 90, by: 15) {
            vm.updateSweepTwistDrag(ray: try ringRay(vm, degrees), screenAlong: 0)
        }
        XCTAssertEqual(vm.toolContext?.sweepDesign?.twist.value ?? 0, 90, accuracy: 1e-6)
        XCTAssertEqual(EditorViewModel.SweepPreviewDebug.counts.all, 0, "no kernel per tick")
        XCTAssertEqual(EditorViewModel.SweepPreviewDebug.meshBuilds, 6)

        EditorViewModel.approxPauseDelay = 0.05
        vm.updateSweepTwistDrag(ray: try ringRay(vm, 95), screenAlong: 0)
        let twist = vm.toolContext?.sweepDesign?.twist.value
        waitUntil("the pause build lands") {
            vm.sweepPreviewJobs.isIdle && vm.sweepPreview.exact?.input.design.twist.value == twist
        }
        XCTAssertEqual(EditorViewModel.SweepPreviewDebug.counts.all, 1)
        XCTAssertNotNil(vm.sweepPreview.mesh, "the mesh stays while the finger is down")
        vm.endSweepTwistDrag()
        XCTAssertTrue(showsExact(vm), "already validated: the exact body shows on release")
        XCTAssertEqual(EditorViewModel.SweepPreviewDebug.counts.all, 1, "and is not built again")
        XCTAssertEqual(EditorViewModel.SweepPreviewDebug.counts.main, 0)
    }

    /// The options button and the arrow's pill follow the outline, which a
    /// drag must leave alone.
    func testATwistDragLeavesTheOutlineAlone() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        let before = vm.toolOutline
        vm.setSweepTwist(40)
        vm.setSweepScale(1.5)
        XCTAssertEqual(vm.toolOutline, before)
        vm.updateSweepDesign { $0.corner = .round }
        XCTAssertNotEqual(vm.toolOutline, before)
    }

    func testStepsLandOnMultiples() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.setSweepTwist(7)
        vm.stepSweepTwist(up: true)
        XCTAssertEqual(vm.toolContext?.sweepDesign?.twist.value ?? 0, 10, accuracy: 1e-9)
        vm.stepSweepTwist(up: false)
        vm.stepSweepTwist(up: false)
        vm.stepSweepTwist(up: false)
        XCTAssertEqual(vm.toolContext?.sweepDesign?.twist.value ?? 0, -5, accuracy: 1e-9)
        for _ in 0..<12 { vm.stepSweepScale(up: false) }
        XCTAssertEqual(vm.toolContext?.sweepDesign?.scale.value ?? 0, 0.1, accuracy: 1e-9)
    }

    func testAStaleResultIsDropped() throws {
        let vm = try armed()
        EditorViewModel.SweepPreviewDebug.buildDelay = 0.3
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.setSweepScale(2)
        waitUntil("the first build lands") { vm.sweepPreview.exact?.input.design.scale.value == 1 }
        XCTAssertNil(vm.toolContext?.preview, "a result for scale 1 never stands for 2")
        XCTAssertNotNil(vm.sweepPreview.mesh)
        XCTAssertEqual(try exactVolume(vm), 40 * 7 / 3.0, accuracy: 0.05)
    }

    func testAnImpossibleScaleHoldsTheLastSolidAndIsNotCommitted() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        _ = try exactVolume(vm)
        vm.setSweepScale(0)
        XCTAssertNotNil(vm.sweepInvalidReason)
        XCTAssertEqual(vm.sweepHandleState?.isValid, false)
        XCTAssertNotNil(vm.sweepPreviewDrawable, "the last good solid stays")
        vm.commitTool()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNotNil(vm.toolContext, "still in the tool")
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
    }

    // MARK: Done

    func testDoneWhileTheBuildRunsWaitsThenCommitsTheExactBRep() throws {
        let vm = try armed()
        EditorViewModel.SweepPreviewDebug.buildDelay = 0.3
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.commitTool()
        XCTAssertTrue(vm.isComputingSweepCommit)
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
        vm.setSweepTwist(50)
        XCTAssertEqual(vm.toolContext?.sweepDesign?.twist.value, 0, "fixed while a Done waits")
        waitCommitted(vm)
        let brep = try XCTUnwrap(vm.session.document.bodies.first?.brep)
        XCTAssertEqual(OCCTKernel.volume(brep), 40, accuracy: 0.01)
        XCTAssertEqual(EditorViewModel.SweepPreviewDebug.counts.main, 0)
    }

    func testCancellingAWaitingDoneKeepsTheTool() throws {
        let vm = try armed()
        EditorViewModel.SweepPreviewDebug.buildDelay = 0.3
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.commitTool()
        vm.cancelSweepCommit()
        XCTAssertFalse(vm.isComputingSweepCommit)
        waitUntil("the exact lands") { self.showsExact(vm) }
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
        XCTAssertNotNil(vm.toolContext)
    }

    /// An empty tap is Done, as in Extrude.
    func testAnEmptyTapCommits() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        _ = try exactVolume(vm)
        vm.handle(.tap(ray: groundRay(-300, 300)))
        waitCommitted(vm)
    }

    // MARK: Result

    /// 20 x 20 x 4, somewhere between y 0 and 10: the sweep goes through it.
    private func addBlock(_ vm: EditorViewModel) {
        var document = vm.session.document
        var placement = Transform3D.identity
        placement.translation = SIMD3(0, 5, 0)
        let spec = PrimitiveSpec.box(width: 20, depth: 20, height: 4)
        let body = Body(name: "Block", transform: .identity,
                        euclidMesh: Mesh.primitive(spec).transformed(by: placement.euclid),
                        revision: document.nextRevision())
        let node = FeatureNode(name: "Block", kind: .primitive(spec: spec, placement: placement),
                               outputBodyIDs: [body.id])
        vm.session.perform(CompositeCommand(title: "Block", commands: [
            AddBodyCommand(body: body), AppendFeatureCommand(node: node),
        ]))
    }

    func testSubtractCutsAndTheGhostIsTranslucent() throws {
        let vm = try armed()
        addBlock(vm)
        vm.handle(.tap(ray: wallRay(0, 1)))
        XCTAssertEqual(vm.sweepPreviewDrawable?.isTranslucent, false)
        vm.setBooleanOverride(.subtract)
        XCTAssertEqual(vm.sweepPreviewDrawable?.isTranslucent, true)
        vm.commitTool()
        waitCommitted(vm)
        let after = OCCTKernel.volume(try XCTUnwrap(vm.session.document.bodies.first?.brep))
        XCTAssertEqual(after, 1600 - 16, accuracy: 0.01)
    }

    func testNewBodyLeavesTheOtherAlone() throws {
        let vm = try armed()
        addBlock(vm)
        vm.handle(.tap(ray: wallRay(0, 1)))
        vm.setBooleanOverride(.newBody)
        vm.commitTool()
        waitCommitted(vm, bodies: 2)
    }

    // MARK: History

    func testTheRecordedSweepIsEditedAgain() throws {
        let vm = try armed()
        vm.handle(.tap(ray: wallRay(0, 5)))
        vm.handle(.tap(ray: wallRay(5, 10)))
        vm.commitTool()
        waitCommitted(vm)
        let id = try XCTUnwrap(vm.session.document.features.nodes.last?.id)
        func design() -> SweepDesign? {
            guard case let .sweep(_, _, _, _, _, design)? = vm.session.document.features.node(id)?.kind else { return nil }
            return design
        }
        func volume() -> Double { vm.session.document.bodies.first?.brep.map { OCCTKernel.volume($0) } ?? 0 }
        XCTAssertEqual(design()?.path.count, 2, "the exact path is recorded")
        XCTAssertEqual(volume(), 80, accuracy: 0.01)

        vm.setFeatureOption(id, key: .sweepCorner, choice: SweepCorner.round.title)
        waitUntil("round rebuilt") { !vm.session.isRebuildPending && abs(volume() - 79.571) < 0.01 }
        XCTAssertEqual(design()?.corner, .round)
        vm.editFeatureScalar(id, key: .endScale, value: 2)
        waitUntil("scaled") { !vm.session.isRebuildPending && volume() > 120 }
        XCTAssertEqual(design()?.scale.value, 2)
        vm.editFeatureScalar(id, key: .twist, value: 30)
        waitUntil("twisted") { !vm.session.isRebuildPending && design()?.twist.value == 30 }
        XCTAssertNil(vm.session.lastEvalErrors[id])
        XCTAssertGreaterThan(volume(), 100)
    }
    #endif
}
