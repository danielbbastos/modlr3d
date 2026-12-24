//
//  LoftToolTests.swift
//  modlr3dTests
//
//  The Loft tool's live flow (in the style of `SweepPreviewTests`): sections
//  tapped in and out with the loft showing from two, the mesh first and the
//  exact solid swapped in, end settings, the magnitude arrow's drafts with no
//  kernel on the main thread, the way back from an invalid drag, the mesh
//  fallback's warning, Done waiting off the main actor, a loft off a body's
//  face joining that body, and backing out.
//
//  The squares are 4 x 4 over world x 0…4, z -4…0 at y 0, 10 and 20: two
//  of them loft at G0 to a 160 prism.
//

import Euclid
import SwiftData
import XCTest
import simd
@testable import modlr3d

@MainActor
final class LoftToolTests: XCTestCase {

    private static var retained: [EditorViewModel] = []
    private var snapWas = AppSettings.shared.snapToGrid

    override func setUp() {
        super.setUp()
        snapWas = AppSettings.shared.snapToGrid
    }

    override func tearDown() {
        #if DEBUG
        waitUntil("in-flight loft jobs finish") { EditorViewModel.LoftPreviewDebug.jobsInFlight == 0 }
        waitUntil("searches end") {
            EditorViewModel.TouchSearchDebug.counts.all == EditorViewModel.TouchSearchDebug.searchesEnded
        }
        EditorViewModel.approxPauseDelay = 0.2
        EditorViewModel.LoftPreviewDebug.reset()
        EditorViewModel.TouchSearchDebug.reset()
        LoftSolidKit.debugForceKernelFailure = false
        #endif
        AppSettings.shared.snapToGrid = snapWas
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

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 40, Float(z)), direction: SIMD3(0, -1, 0))
    }

    private func up(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), -40, Float(z)), direction: SIMD3(0, 1, 0))
    }

    private func square(_ y: Double, u: Double = 0, side: Double = 4) -> Sketch {
        let inset = (4 - side) / 2
        return Sketch(name: "S\(Int(y))", plane: .offsetGround(y: y),
                      entities: [.rect(id: UUID(), min: SIMD2(u + inset, inset),
                                       max: SIMD2(u + inset + side, inset + side))])
    }

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Loft Tool")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// Squares at y 0 (armed in Loft), 10 and 20 (the latter hidden from a
    /// tap at y 10 by nothing: taps come from above, so y 20 is hit first
    /// only where it lies).
    private func armed(extraAt20: Bool = false, topSide: Double = 4) throws -> EditorViewModel {
        let vm = try makeViewModel()
        vm.session.perform(AddSketchCommand(sketch: square(0)))
        vm.session.perform(AddSketchCommand(sketch: square(10, side: topSide)))
        if extraAt20 { vm.session.perform(AddSketchCommand(sketch: square(20, u: 10))) }
        vm.startExtrude(with: try XCTUnwrap(vm.profileHit(ray: up(2, -2))))
        vm.beginLoftProfilePick()
        XCTAssertEqual(vm.mode, .pickingLoftProfiles)
        return vm
    }

    private func showsExact(_ vm: EditorViewModel) -> Bool {
        vm.loftPreviewJobs.isIdle && vm.loftPreview.mesh == nil && vm.toolContext?.preview?.brep != nil
            && vm.loftPreview.exact?.input == vm.currentLoftInput
    }

    private func exactVolume(_ vm: EditorViewModel, file: StaticString = #filePath, line: UInt = #line) throws -> Double {
        waitUntil("the exact loft lands") { self.showsExact(vm) }
        return OCCTKernel.volume(try XCTUnwrap(vm.toolContext?.preview?.brep, file: file, line: line))
    }

    private func waitCommitted(_ vm: EditorViewModel, bodies: Int = 1) {
        waitUntil("committed") {
            vm.toolContext == nil && vm.session.document.bodies.count == bodies && !vm.session.isRebuildPending
        }
    }

    /// A ray square to the end's arrow, through the point `magnitude` units
    /// out along it.
    private func arrowRay(_ vm: EditorViewModel, _ side: LoftEndSide, magnitude: Double) throws -> Ray {
        let handle = try XCTUnwrap(vm.loftEndHandle(side))
        let d = try XCTUnwrap(handle.direction)
        var across = simd_cross(d, SIMD3(1, 0, 0))
        if simd_length(across) < 0.1 { across = simd_cross(d, SIMD3(0, 0, 1)) }
        across = simd_normalize(across)
        let target = handle.rim + d * handle.unit * magnitude
        let origin = target + across * 50
        return Ray(origin: SIMD3<Float>(Float(origin.x), Float(origin.y), Float(origin.z)),
                   direction: SIMD3<Float>(Float(-across.x), Float(-across.y), Float(-across.z)))
    }

    #if DEBUG
    // MARK: Sections

    func testSectionsAreAddedRemovedAndCleared() throws {
        let vm = try armed(extraAt20: true)
        XCTAssertEqual(vm.toolOutline?.loftSectionNames, ["Profile 1"])
        XCTAssertNil(vm.loftPreviewDrawable, "nothing with one section")
        XCTAssertTrue(vm.loftEndHandles.isEmpty)
        vm.handle(.tap(ray: down(2, -2)))
        XCTAssertEqual(vm.toolContext?.loftSections.count, 2)
        XCTAssertNotNil(vm.loftPreview.mesh, "the mesh shows at once")
        XCTAssertNotNil(vm.loftPreviewDrawable)
        XCTAssertEqual(vm.loftEndHandles.map(\.continuity), [.positional, .positional], "G0 at both ends")
        XCTAssertTrue(vm.loftEndHandles.allSatisfy { $0.direction == nil }, "no arrow at G0")
        XCTAssertEqual(try exactVolume(vm), 160, accuracy: 0.01)

        vm.handle(.tap(ray: down(2, -2)))
        XCTAssertEqual(vm.toolContext?.loftSections.count, 1, "a second tap takes it off")
        XCTAssertNil(vm.loftPreviewDrawable)
        vm.handle(.tap(ray: down(2, -2)))
        vm.handle(.tap(ray: down(12, -2)))
        XCTAssertEqual(vm.toolOutline?.loftSectionNames, ["Profile 1", "Profile 2", "Profile 3"])
        vm.removeLoftSection(at: 1)
        XCTAssertEqual(vm.toolOutline?.loftProfileCount, 2)
        vm.clearLoftSections()
        XCTAssertEqual(vm.toolOutline?.loftProfileCount, 0)
        XCTAssertNil(vm.loftInvalidReason)
        XCTAssertEqual(vm.mode, .pickingLoftProfiles, "still picking")
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, 3, "only the three sketches")
        XCTAssertEqual(EditorViewModel.LoftPreviewDebug.counts.main, 0)
    }

    func testTheSectionsStayHighlightedOverThePreview() throws {
        let vm = try armed()
        vm.handle(.tap(ray: down(2, -2)))
        XCTAssertTrue(vm.scene.sketchLines.contains { $0.onTop }, "outlines show through the preview")
    }

    func testAClosedLoftNeedsThreeSections() throws {
        let vm = try armed(extraAt20: true)
        vm.handle(.tap(ray: down(2, -2)))
        vm.setLoftPeriodic(true)
        XCTAssertEqual(vm.toolOutline?.loftChoices?.periodic, false)
        vm.handle(.tap(ray: down(12, -2)))
        vm.setLoftPeriodic(true)
        XCTAssertEqual(vm.toolOutline?.loftChoices?.periodic, true)
        vm.removeLoftSection(at: 2)
        XCTAssertEqual(vm.toolOutline?.loftChoices?.periodic, false, "off again below three")
    }

    // MARK: Settings

    func testSettingsStepsAndG0KeepsTheMagnitude() throws {
        let vm = try armed()
        vm.handle(.tap(ray: down(2, -2)))
        let before = vm.toolOutline
        vm.setLoftMagnitude(.end, 2)
        XCTAssertEqual(vm.toolOutline, before, "a magnitude leaves the outline alone")
        vm.setLoftContinuity(.end, .normal)
        XCTAssertNotEqual(vm.toolOutline, before)
        XCTAssertEqual(vm.loftEndHandle(.end)?.continuity.badge, "Normal")
        XCTAssertNotNil(vm.loftEndHandle(.end)?.direction)
        vm.setLoftMagnitude(.end, 1.04)
        vm.stepLoftMagnitude(.end, up: true)
        XCTAssertEqual(vm.loftMagnitude(.end), 1.1, accuracy: 1e-9)
        vm.stepLoftMagnitude(.end, up: false)
        vm.stepLoftMagnitude(.end, up: false)
        XCTAssertEqual(vm.loftMagnitude(.end), 0.9, accuracy: 1e-9)
        vm.setLoftMagnitude(.end, 50)
        XCTAssertEqual(vm.loftMagnitude(.end), LoftDesign.maxMagnitude)
        vm.setLoftMagnitude(.end, 2.5)
        vm.setLoftContinuity(.end, .positional)
        XCTAssertEqual(vm.loftMagnitude(.end), 2.5, "kept at G0")
        XCTAssertNil(vm.loftEndHandle(.end)?.direction)
        XCTAssertEqual(try exactVolume(vm), 160, accuracy: 0.01, "and has no effect there")
    }

    func testTheMeshShowsFirstThenTheExactSolid() throws {
        let vm = try armed()
        EditorViewModel.LoftPreviewDebug.buildDelay = 0.2
        vm.handle(.tap(ray: down(2, -2)))
        XCTAssertNotNil(vm.loftPreview.mesh)
        XCTAssertNil(vm.toolContext?.preview)
        _ = try exactVolume(vm)
        XCTAssertNil(vm.loftPreview.mesh, "swapped out")
        XCTAssertNotNil(vm.loftPreviewDrawable)
        XCTAssertNil(vm.loftWarning)
    }

    // MARK: Drag

    func testAMagnitudeDragDraftsWithNoKernelAndReleaseBuildsExact() throws {
        AppSettings.shared.snapToGrid = true
        EditorViewModel.approxPauseDelay = 10
        // A tapering loft, so the end's bulge changes the volume.
        let vm = try armed(topSide: 2)
        vm.handle(.tap(ray: down(2, -2)))
        vm.setLoftContinuity(.end, .normal)
        let g = try exactVolume(vm)
        EditorViewModel.LoftPreviewDebug.reset()
        XCTAssertTrue(vm.beginLoftMagnitudeDrag(.end, ray: try arrowRay(vm, .end, magnitude: 1)))
        for m in [1.2, 1.3, 1.4, 1.5] {
            vm.updateLoftMagnitudeDrag(ray: try arrowRay(vm, .end, magnitude: m), screenAlong: 0)
        }
        XCTAssertEqual(vm.loftMagnitude(.end), 1.5, accuracy: 1e-9)
        XCTAssertEqual(EditorViewModel.LoftPreviewDebug.counts.all, 0, "no kernel per tick")
        XCTAssertEqual(EditorViewModel.LoftPreviewDebug.meshBuilds, 4)
        XCTAssertEqual(vm.loftPreview.mesh?.isDraft, true)
        vm.endLoftMagnitudeDrag()
        let after = try exactVolume(vm)
        XCTAssertNotEqual(after, g, accuracy: 1e-3, "the bulge changes the solid")
        XCTAssertEqual(EditorViewModel.LoftPreviewDebug.counts.main, 0)
    }

    func testReleaseAtAnInvalidMagnitudeGoesBackToTheLastGood() throws {
        EditorViewModel.approxPauseDelay = 10
        let vm = try armed()
        vm.handle(.tap(ray: down(2, -2)))
        vm.setLoftContinuity(.start, .normal)
        _ = try exactVolume(vm)
        // As if the kernel had refused the loft at 4.
        var design = try XCTUnwrap(vm.toolContext?.loftDesign)
        design.start.magnitude = Expr(value: 4)
        let refused = EditorViewModel.LoftSessionInput(instance: try XCTUnwrap(vm.toolContext?.instance), design: design)
        vm.loftPreview.refused = (refused, LoftLayout.Problem.crossesItself.message)
        XCTAssertTrue(vm.beginLoftMagnitudeDrag(.start, ray: try arrowRay(vm, .start, magnitude: 1)))
        vm.updateLoftMagnitudeDrag(ray: try arrowRay(vm, .start, magnitude: 4), screenAlong: 0)
        XCTAssertNotNil(vm.loftInvalidReason)
        XCTAssertEqual(vm.loftEndHandle(.start)?.isValid, false)
        XCTAssertNil(vm.loftPreviewDrawable, "the preview goes")
        vm.endLoftMagnitudeDrag()
        XCTAssertEqual(vm.loftMagnitude(.start), 1, accuracy: 1e-9)
        XCTAssertNil(vm.loftInvalidReason)
    }

    // MARK: Errors

    func testAnErrorBlocksDoneAndKeepsTheSectionsAndBadges() throws {
        let vm = try armed()
        vm.handle(.tap(ray: down(2, -2)))
        _ = try exactVolume(vm)
        // Straight over each other: no direction for a tangent end.
        vm.setLoftContinuity(.start, .tangent)
        XCTAssertEqual(vm.loftInvalidReason, LoftLayout.Problem.tangentNeedsOffset.message)
        XCTAssertNil(vm.loftPreviewDrawable)
        XCTAssertEqual(vm.loftEndHandles.count, 2, "the badges stay")
        XCTAssertTrue(vm.scene.sketchLines.contains { $0.onTop }, "and the sections")
        XCTAssertFalse(ToolPillState.canApply(vm))
        XCTAssertEqual(ToolPillState.description(vm), LoftLayout.Problem.tangentNeedsOffset.message)
        vm.commitTool()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertNotNil(vm.toolContext)
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
    }

    func testAMeshFallbackWarnsBeforeAndAfterDone() throws {
        LoftSolidKit.debugForceKernelFailure = true
        let vm = try armed()
        vm.handle(.tap(ray: down(2, -2)))
        waitUntil("the build lands") { vm.loftPreviewJobs.isIdle && vm.loftPreview.exact != nil }
        XCTAssertEqual(vm.loftWarning, LoftSolidKit.meshFallbackWarning)
        XCTAssertNil(vm.loftInvalidReason)
        XCTAssertNotNil(vm.loftPreviewDrawable, "the mesh stays")
        XCTAssertNil(vm.toolContext?.preview?.brep)
        XCTAssertTrue(ToolPillState.canApply(vm))
        vm.commitTool()
        waitCommitted(vm)
        XCTAssertNil(vm.session.document.bodies.first?.brep)
        XCTAssertEqual(vm.notice, LoftSolidKit.meshFallbackWarning)
    }

    /// A cut into a body whose own step no longer rebuilds: the replay
    /// fails and the cut is made on the mesh. Its row says so at once.
    private func cutMadeOnTheMesh(owned: Bool = true) throws -> (EditorViewModel, FeatureNode?) {
        let vm = try armed()
        var body = Body(name: "Block", euclidMesh: Mesh.cube(center: Vector(0, 5, -2), size: Vector(4, 2, 4)), revision: 1)
        body.brep = nil
        vm.session.perform(AddBodyCommand(body: body))
        if owned {
            let gone = ProfileRef(sketchID: SketchID(), entityIDs: [UUID()], holeEntityIDs: [], seedPoint: .zero)
            vm.session.perform(AppendFeatureCommand(node: FeatureNode(name: "Lost", kind: .designedLoft(
                LoftDesign(sections: [.profile(gone), .profile(gone)]),
                boolean: BooleanIntent(op: .newBody, resolvedTargets: [])), outputBodyIDs: [body.id])))
        }
        vm.handle(.tap(ray: down(3, -2)))
        XCTAssertEqual(vm.toolContext?.loftSections.count, 2)
        vm.setBooleanOverride(.subtract)
        waitUntil("the build lands") { vm.loftPreviewJobs.isIdle && vm.loftPreview.exact != nil }
        vm.notice = nil
        vm.commitTool()
        waitUntil("cut") { vm.toolContext == nil && !vm.session.isRebuildPending }
        XCTAssertNil(vm.errorMessage)
        XCTAssertNil(try XCTUnwrap(vm.session.document.body(with: body.id)).brep)
        let node = vm.session.document.features.nodes.last {
            if case let .loft(_, boolean, _) = $0.kind { return boolean.op == .subtract }
            return false
        }
        XCTAssertEqual(node != nil, owned)
        return (vm, node)
    }

    func testACutMadeOnTheMeshWarnsOnItsRowAtOnce() throws {
        let (vm, node) = try cutMadeOnTheMesh()
        let row = try XCTUnwrap(vm.historyRows.first { $0.id == node?.id })
        XCTAssertEqual(row.warningText, LoftSolidKit.meshResultWarning, "the loft was exact")
        XCTAssertEqual(vm.notice, LoftSolidKit.meshResultWarning)
    }

    func testAMeshLoftCutOnTheMeshNamesTheLoft() throws {
        LoftSolidKit.debugForceKernelFailure = true
        let (vm, node) = try cutMadeOnTheMesh()
        let row = try XCTUnwrap(vm.historyRows.first { $0.id == node?.id })
        XCTAssertEqual(row.warningText, LoftSolidKit.meshFallbackWarning)
        XCTAssertEqual(vm.notice, LoftSolidKit.meshFallbackWarning)
    }

    func testAnExactLoftCutIntoABodyWithoutHistoryDoesNotBlameTheLoft() throws {
        let (vm, _) = try cutMadeOnTheMesh(owned: false)
        XCTAssertEqual(vm.notice, LoftSolidKit.meshResultWarning)
    }

    /// A cut through two bodies: the first already a mesh, the last exact.
    func testACutThatLeavesOneOfTwoBodiesAMeshWarns() throws {
        let vm = try makeViewModel()
        let low = square(2, u: -2, side: 4), high = square(3, u: -2, side: 4)
        for sketch in [low, high] { vm.session.perform(AddSketchCommand(sketch: sketch)) }
        func ref(_ sketch: Sketch) -> ProfileRef {
            ProfileRef(sketchID: sketch.id, entityIDs: sketch.entities.map(\.id), holeEntityIDs: [],
                       seedPoint: SIMD2(0, 2))
        }
        let mesh = BodyID(), exact = BodyID()
        LoftSolidKit.debugForceKernelFailure = true
        vm.session.recordAndRebuild([FeatureNode(name: "Loft", kind: .designedLoft(
            LoftDesign(sections: [.profile(ref(low)), .profile(ref(high))]),
            boolean: BooleanIntent(op: .newBody, resolvedTargets: [])), outputBodyIDs: [mesh])], title: "Loft") {}
        waitUntil("mesh body") { !vm.session.isRebuildPending && vm.session.document.body(with: mesh) != nil }
        LoftSolidKit.debugForceKernelFailure = false
        var placement = Transform3D.identity
        placement.translation = SIMD3(0, 6, -2)
        vm.session.recordAndRebuild([FeatureNode(name: "Box", kind: .primitive(
            spec: .box(width: 4, depth: 4, height: 1), placement: placement), outputBodyIDs: [exact])], title: "Box") {}
        waitUntil("box") { !vm.session.isRebuildPending && vm.session.document.body(with: exact) != nil }
        XCTAssertNil(vm.session.document.body(with: mesh)?.brep)

        // The loft runs over x 0…4, so it takes half of each body.
        vm.session.perform(AddSketchCommand(sketch: square(0)))
        vm.session.perform(AddSketchCommand(sketch: square(10)))
        vm.startExtrude(with: try XCTUnwrap(vm.profileHit(ray: up(3, -2))))
        vm.beginLoftProfilePick()
        vm.handle(.tap(ray: down(3, -2)))
        vm.setBooleanOverride(.subtract)
        XCTAssertEqual(vm.toolContext?.loftSections.count, 2)
        waitUntil("the exact lands") { self.showsExact(vm) }
        vm.notice = nil
        vm.commitTool()
        waitUntil("cut") { vm.toolContext == nil && !vm.session.isRebuildPending }
        let lofts = vm.session.document.features.nodes.filter {
            if case let .loft(_, boolean, _) = $0.kind { return boolean.op == .subtract }
            return false
        }
        XCTAssertEqual(lofts.count, 2, "one step per body")
        XCTAssertNil(vm.session.document.body(with: mesh)?.brep)
        XCTAssertNotNil(vm.session.document.body(with: exact)?.brep)
        XCTAssertNotNil(vm.notice, "one of them is a mesh")
    }

    // MARK: Done

    func testDoneWhileTheBuildRunsWaitsThenCommitsTheExactBRep() throws {
        let vm = try armed()
        EditorViewModel.LoftPreviewDebug.buildDelay = 0.3
        vm.handle(.tap(ray: down(2, -2)))
        let undoBefore = vm.session.undoStack.undoCommands.count
        vm.commitTool()
        XCTAssertTrue(vm.isComputingLoftCommit)
        XCTAssertTrue(vm.isComputingCommit)
        vm.setLoftMagnitude(.end, 3)
        vm.setLoftContinuity(.end, .normal)
        XCTAssertEqual(vm.toolContext?.loftDesign?.end.continuity, .positional, "fixed while a Done waits")
        waitCommitted(vm)
        let brep = try XCTUnwrap(vm.session.document.bodies.first?.brep)
        XCTAssertEqual(OCCTKernel.volume(brep), 160, accuracy: 0.01)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore + 1, "one undo step")
        guard case let .loft(sections, _, design?)? = vm.session.document.features.nodes.last?.kind else {
            return XCTFail("a designed loft is recorded")
        }
        XCTAssertEqual(sections.count, 2)
        XCTAssertEqual(design.sections.count, 2)
        XCTAssertNil(vm.notice, "exact: nothing to say")
        XCTAssertEqual(EditorViewModel.LoftPreviewDebug.counts.main, 0)
    }

    func testCancellingAWaitingDoneKeepsTheTool() throws {
        let vm = try armed()
        EditorViewModel.LoftPreviewDebug.buildDelay = 0.3
        vm.handle(.tap(ray: down(2, -2)))
        vm.commitTool()
        vm.cancelLoftCommit()
        XCTAssertFalse(vm.isComputingLoftCommit)
        waitUntil("the exact lands") { self.showsExact(vm) }
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
        XCTAssertNotNil(vm.toolContext)
    }

    // MARK: Faces

    /// A 4-cube with its top at y 0 over x 20…24, z -4…0, and a square at
    /// y 10 over x 26…30.
    private func faceScene() throws -> (EditorViewModel, BodyID) {
        let vm = try makeViewModel()
        let body = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(22, -4, -2)
        vm.session.recordAndRebuild([FeatureNode(
            id: FeatureID(), name: "Box",
            kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: placement),
            outputBodyIDs: [body])], title: "Box") {}
        waitUntil("box") { !vm.session.isRebuildPending && vm.session.document.body(with: body) != nil }
        vm.session.perform(AddSketchCommand(sketch: square(10, u: 26)))
        return (vm, body)
    }

    func testALoftFromASelectedFaceJoinsItsBodyAndBacksOutToTheFace() throws {
        let (vm, body) = try faceScene()
        vm.handle(.tap(ray: down(22, -2)))
        guard case .faceSelected(body) = vm.mode else { return XCTFail("face not selected: \(vm.mode)") }
        let faceContext = try XCTUnwrap(vm.toolContext?.instance)
        XCTAssertTrue(vm.canStartLoftFromFace)
        XCTAssertTrue(vm.runCommand("model.loft"))
        XCTAssertEqual(vm.mode, .pickingLoftProfiles)
        XCTAssertEqual(vm.toolOutline?.loftSectionNames, ["Face 1"])
        vm.cancelToolFromPill()
        XCTAssertEqual(vm.mode, .faceSelected(body), "back to the face")
        XCTAssertEqual(vm.toolContext?.instance, faceContext)

        vm.beginLoftProfilePick()
        vm.handle(.tap(ray: down(28, -2)))
        XCTAssertEqual(vm.toolOutline?.loftSectionNames, ["Face 1", "Profile 2"])
        XCTAssertEqual(try exactVolume(vm), 160, accuracy: 0.01)
        vm.commitTool()
        waitCommitted(vm)
        let joined = try XCTUnwrap(vm.session.document.body(with: body)?.brep)
        XCTAssertEqual(OCCTKernel.volume(joined), 64 + 160, accuracy: 0.05, "Auto joins the face's body")
    }

    func testFacesPickedOnTwoBodiesLoftAtOnceAndBackOutToThePicks() throws {
        let (vm, _) = try faceScene()
        // A second cube over x 26…30, its bottom at y 10.
        let upper = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(28, 10, -2)
        vm.session.recordAndRebuild([FeatureNode(
            id: FeatureID(), name: "Upper",
            kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: placement),
            outputBodyIDs: [upper])], title: "Upper") {}
        waitUntil("upper") { !vm.session.isRebuildPending && vm.session.document.body(with: upper) != nil }
        for sketch in vm.session.document.sketches {
            vm.session.perform(try XCTUnwrap(DeleteSketchCommand(id: sketch.id, document: vm.session.document)))
        }
        vm.tapInput = .pencil
        defer { vm.tapInput = .pointer }
        vm.handle(.tap(ray: down(22, -2)))
        XCTAssertFalse(vm.canStartLoftFromPickedFaces, "one face is Offset Face's")
        vm.handle(.tap(ray: up(28, -2)))
        XCTAssertEqual(vm.selectionCountText, "2 faces")
        XCTAssertNil(vm.commandBlocker("model.loft"))
        XCTAssertTrue(vm.runCommand("model.loft"))
        XCTAssertEqual(vm.mode, .pickingLoftProfiles)
        XCTAssertEqual(vm.toolOutline?.loftSectionNames, ["Face 1", "Face 2"])
        XCTAssertEqual(try exactVolume(vm), 160, accuracy: 0.01)
        vm.cancelToolFromPill()
        XCTAssertEqual(vm.selectionCountText, "2 faces", "back to the picks")
        XCTAssertNil(vm.toolContext)
        XCTAssertNil(vm.loftReturnPick)
    }

    func testACurvedFaceIsNotASection() throws {
        let vm = try armed()
        let body = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(40, 0, 0)
        vm.session.recordAndRebuild([FeatureNode(
            id: FeatureID(), name: "Cylinder",
            kind: .primitive(spec: .cylinder(radius: 3, height: 4), placement: placement),
            outputBodyIDs: [body])], title: "Cylinder") {}
        waitUntil("cylinder") { !vm.session.isRebuildPending && vm.session.document.body(with: body) != nil }
        // Into the side of the cylinder.
        vm.handle(.tap(ray: Ray(origin: SIMD3(40, 1, 30), direction: SIMD3(0, 0, -1))))
        XCTAssertEqual(vm.toolContext?.loftSections.count, 1)
        XCTAssertNotNil(vm.notice)
    }

    // MARK: Profiles of several sketches

    /// Across to the square at `y` from the side, just above its plane, so
    /// no other plane lies in between.
    private func side(_ y: Double) -> Ray {
        Ray(origin: SIMD3(40, Float(y) + 0.5, -2), direction: simd_normalize(SIMD3<Float>(-38, -0.5, 0)))
    }

    /// Squares at y 0, 10 and 20, each in its own sketch, tapped in order.
    private func pickedAcross() throws -> (EditorViewModel, [Sketch]) {
        let vm = try makeViewModel()
        let sketches = [square(0), square(10), square(20)]
        for sketch in sketches { vm.session.perform(AddSketchCommand(sketch: sketch)) }
        vm.handle(.tap(ray: side(0)))
        XCTAssertEqual(vm.mode, .extruding)
        vm.handle(.tap(ray: side(10)))
        vm.handle(.tap(ray: side(20)))
        return (vm, sketches)
    }

    private func armedFills(_ vm: EditorViewModel) -> Int {
        vm.scene.profileFills.filter { $0.color == SIMD4<Float>(0.16, 0.55, 1.0, 0.45) }.count
    }

    func testProfilesOfThreeSketchesLoftInTapOrderAtOnce() throws {
        let (vm, sketches) = try pickedAcross()
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.pickedProfiles.map(\.sketchID), sketches.map(\.id))
        XCTAssertEqual(vm.toolOutline?.spansSketches, true)
        XCTAssertEqual(vm.toolOutline?.pickedProfileCount, 3)
        XCTAssertEqual(armedFills(vm), 3, "each lights up")
        XCTAssertNil(vm.pullArrowState, "nothing to pull")
        XCTAssertFalse(vm.beginToolDrag(ray: side(0)))
        vm.setExtrudeDistance(5)
        XCTAssertEqual(vm.toolContext?.distance, 0)
        XCTAssertFalse(vm.toolHasOptions)
        XCTAssertFalse(ToolPillState.canApply(vm))
        XCTAssertEqual(ToolPillState.description(vm), "3 profiles selected. Tap Loft to join them.")
        XCTAssertEqual(ToolPillState.pickCount(vm), "3 profiles")
        vm.beginRevolveAxisPick()
        vm.beginSweepPathPick()
        XCTAssertEqual(vm.mode, .extruding, "Revolve and Sweep take one profile")

        XCTAssertTrue(vm.runCommand("model.loft", honoringSingleKeyAction: false))
        XCTAssertEqual(vm.mode, .pickingLoftProfiles)
        XCTAssertEqual(vm.toolContext?.loftSections.map(\.sketchID), sketches.map(\.id), "in tap order")
        XCTAssertNotNil(vm.loftPreviewDrawable, "the preview is up at once")
        XCTAssertEqual(try exactVolume(vm), 320, accuracy: 0.05)
        let undoBefore = vm.session.undoStack.undoCommands.count
        vm.commitTool()
        waitCommitted(vm)
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(vm.session.document.bodies.first?.brep)), 320, accuracy: 0.05)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore + 1)
    }

    func testAPickedProfileIsTakenOutAndTheFirstOutReArmsFromTheNext() throws {
        let (vm, sketches) = try pickedAcross()
        vm.handle(.tap(ray: side(10)))
        XCTAssertEqual(vm.toolContext?.pickedProfiles.map(\.sketchID), [sketches[0].id, sketches[2].id])
        XCTAssertEqual(armedFills(vm), 2)
        vm.handle(.tap(ray: side(0)))
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.sketchID, sketches[2].id, "armed on the next one")
        XCTAssertEqual(vm.toolContext?.pickedProfiles.count, 1)
        XCTAssertEqual(vm.toolOutline?.spansSketches, false)
        XCTAssertNotNil(vm.pullArrowState, "a plain extrude again")
        vm.setExtrudeDistance(3)
        XCTAssertEqual(vm.toolContext?.distance, 3)
    }

    func testAnEmptyTapClearsThePicks() throws {
        let (vm, _) = try pickedAcross()
        vm.handle(.tap(ray: Ray(origin: SIMD3(100, 40, 100), direction: SIMD3(0, -1, 0))))
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(armedFills(vm), 0)
    }

    func testBackFromTheLoftReturnsToThePicks() throws {
        let (vm, sketches) = try pickedAcross()
        vm.beginLoftProfilePick()
        XCTAssertEqual(vm.toolContext?.loftSections.count, 3)
        vm.cancelToolFromPill()
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.distance, 0)
        XCTAssertEqual(vm.toolContext?.pickedProfiles.map(\.sketchID), sketches.map(\.id))
        XCTAssertNil(vm.pullArrowState)
        XCTAssertEqual(armedFills(vm), 3)
    }

    func testDeletingAPickedSketchClosesTheTool() throws {
        for lofting in [false, true] {
            let (vm, sketches) = try pickedAcross()
            if lofting { vm.beginLoftProfilePick() }
            vm.deleteItem(.sketch(sketches[1].id))
            XCTAssertNil(vm.toolContext, "lofting \(lofting): not the first pick, still in use")
            XCTAssertEqual(vm.mode, .idle)
            XCTAssertEqual(vm.session.document.sketches.count, 2)
        }
    }

    func testExtrasOfTheSameSketchStillExtrudeAndAPullIgnoresOtherSketches() throws {
        let vm = try makeViewModel()
        let pair = Sketch(name: "Pair", plane: .offsetGround(y: 0), entities: [
            .rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(4, 4)),
            .rect(id: UUID(), min: SIMD2(6, 0), max: SIMD2(10, 4)),
        ])
        vm.session.perform(AddSketchCommand(sketch: pair))
        vm.session.perform(AddSketchCommand(sketch: square(10, u: 20)))
        vm.handle(.tap(ray: down(2, -2)))
        vm.handle(.tap(ray: down(8, -2)))
        XCTAssertEqual(vm.toolContext?.extraProfiles.count, 1)
        XCTAssertEqual(vm.toolOutline?.spansSketches, false)
        XCTAssertNotNil(vm.pullArrowState)
        vm.setExtrudeDistance(5)
        // At a distance another sketch's profile is not picked: the tap commits.
        vm.handle(.tap(ray: down(22, -2)))
        waitUntil("committed") {
            vm.toolContext == nil && !vm.session.document.bodies.isEmpty && !vm.session.isRebuildPending
        }
        let total = vm.session.document.bodies.compactMap(\.brep).map(OCCTKernel.volume).reduce(0, +)
        XCTAssertEqual(total, 2 * 16 * 5, accuracy: 0.05)
    }

    // MARK: Leaving

    func testBackingOutGoesToExtrudeAndLeavesNothing() throws {
        let vm = try armed()
        vm.handle(.tap(ray: down(2, -2)))
        vm.setLoftContinuity(.end, .normal)
        vm.cancelToolFromPill()
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertNotNil(vm.toolContext?.distance)
        waitUntil("the dropped job ends") { vm.loftPreviewJobs.isIdle }
        XCTAssertNil(vm.loftPreview.mesh)
        XCTAssertNil(vm.loftPreview.exact, "its result goes nowhere")
        XCTAssertNil(vm.loftPreview.layout)
        XCTAssertNil(vm.loftPreviewDrawable)
        XCTAssertTrue(vm.loftEndHandles.isEmpty)
        XCTAssertNil(vm.loftInvalidReason)
        XCTAssertNil(vm.loftWarning)
        XCTAssertFalse(vm.scene.sketchLines.contains { $0.onTop })
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
    }
    #endif

    // MARK: Pure

    func testOverlayBoxesArePushedApart() {
        let boxes = [
            LoftOverlayLayout.Box(centre: CGPoint(x: 100, y: 100), size: CGSize(width: 52, height: 52), movable: false),
            LoftOverlayLayout.Box(centre: CGPoint(x: 110, y: 105), size: CGSize(width: 70, height: 28), movable: true),
            LoftOverlayLayout.Box(centre: CGPoint(x: 112, y: 108), size: CGSize(width: 58, height: 26), movable: true),
        ]
        let placed = LoftOverlayLayout.separate(boxes, in: CGRect(x: 0, y: 0, width: 390, height: 844))
        XCTAssertEqual(placed[0], boxes[0].centre, "the arrow stays")
        var frames = boxes.indices.map { i -> CGRect in
            var b = boxes[i]
            b.centre = placed[i]
            return b.frame
        }
        frames = frames.map { $0.insetBy(dx: 1, dy: 1) }
        for i in frames.indices {
            for j in frames.indices where j > i { XCTAssertFalse(frames[i].intersects(frames[j]), "\(i) \(j)") }
        }
    }
}
