//
//  LoftHistoryEditTests.swift
//  modlr3dTests
//
//  A loft step edited from History: its settings as one undo step each, the
//  Loft tool opened on it from its row (settings, sections added, removed
//  and reordered as one edit, cancel, refusals), a face section on the body
//  the loft joined, an old loft kept as it was until its first edit, and the
//  warning a mesh result leaves on its row.
//
//  The squares are 4 x 4 over world x 0…4, z -4…0 at y 0, 10 and 20: two
//  of them loft at G0 to a 160 prism.
//

import SwiftData
import XCTest
import simd
@testable import modlr3d

@MainActor
final class LoftHistoryEditTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        waitUntil("in-flight loft jobs finish") { EditorViewModel.LoftPreviewDebug.jobsInFlight == 0 }
        LoftSolidKit.debugForceKernelFailure = false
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

    private func makeViewModel() throws -> (EditorViewModel, Project, ModelContext) {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Loft History")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return (vm, project, context)
    }

    private func square(_ y: Double, u: Double = 0) -> Sketch {
        Sketch(name: "S\(Int(y))", plane: .offsetGround(y: y),
               entities: [.rect(id: UUID(), min: SIMD2(u, 0), max: SIMD2(u + 4, 4))])
    }

    private func ref(_ sketch: Sketch, u: Double = 0) -> ProfileRef {
        ProfileRef(sketchID: sketch.id, entityIDs: sketch.entities.map(\.id), holeEntityIDs: [],
                   seedPoint: SIMD2(u + 2, 2))
    }

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 40, Float(z)), direction: SIMD3(0, -1, 0))
    }

    private func up(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), -40, Float(z)), direction: SIMD3(0, 1, 0))
    }

    private func settle(_ vm: EditorViewModel) {
        waitUntil("rebuilt") { !vm.session.isRebuildPending }
    }

    private func kind(_ vm: EditorViewModel, _ id: FeatureID) -> FeatureKind? {
        vm.session.document.features.node(id)?.kind
    }

    private func design(_ vm: EditorViewModel, _ id: FeatureID) -> LoftDesign? {
        guard case let .loft(_, _, design)? = kind(vm, id) else { return nil }
        return design
    }

    /// Squares at y 0, 10 and 20 and a loft through the given ones.
    private func lofted(through ys: [Double], designed: Bool = true)
        throws -> (EditorViewModel, FeatureID, BodyID, [Double: Sketch]) {
        let (vm, _, _) = try makeViewModel()
        var sketches: [Double: Sketch] = [:]
        for y in [0.0, 10, 20] {
            let sketch = square(y)
            vm.session.perform(AddSketchCommand(sketch: sketch))
            sketches[y] = sketch
        }
        let refs = ys.map { ref(sketches[$0]!) }
        let boolean = BooleanIntent(op: .newBody, resolvedTargets: [])
        let body = BodyID()
        let kind: FeatureKind = designed
            ? .designedLoft(LoftDesign(sections: refs.map { .profile($0) }), boolean: boolean)
            : .loft(sections: refs, boolean: boolean)
        let node = FeatureNode(name: "Loft", kind: kind, outputBodyIDs: [body])
        vm.session.recordAndRebuild([node], title: "Loft") {}
        settle(vm)
        XCTAssertNil(vm.session.lastEvalErrors[node.id])
        return (vm, node.id, body, sketches)
    }

    private func row(_ vm: EditorViewModel, _ id: FeatureID) throws -> EditorViewModel.FeatureRow {
        try XCTUnwrap(vm.historyRows.first { $0.id == id })
    }

    // MARK: Settings

    func testTheRowShowsTheSettingsAndMagnitudesOnlyPastG0() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        let options = try row(vm, id).options
        XCTAssertEqual(options.map(\.key), [.loftPeriodic, .loftStartContinuity, .loftEndContinuity])
        XCTAssertEqual(options[0].value, .toggle(false))
        XCTAssertEqual(options[1].value, .choice(selected: LoftContinuity.positional.title,
                                                 choices: LoftContinuity.allCases.map(\.title)))
        XCTAssertTrue(try row(vm, id).scalars.isEmpty, "no magnitude at G0")

        vm.setFeatureOption(id, key: .loftEndContinuity, choice: LoftContinuity.normal.title)
        settle(vm)
        XCTAssertEqual(try row(vm, id).scalars.map(\.key), [.loftEndMagnitude])
        XCTAssertEqual(try row(vm, id).scalars.first?.value, 1)
    }

    func testEachSettingIsOneUndoStep() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10, 20])
        let start = vm.session.undoStack.undoCommands.count

        vm.setFeatureOption(id, key: .loftPeriodic, toggle: true)
        settle(vm)
        XCTAssertEqual(design(vm, id)?.periodic, true)
        vm.setFeatureOption(id, key: .loftStartContinuity, choice: LoftContinuity.tangent.title)
        settle(vm)
        XCTAssertEqual(design(vm, id)?.start.continuity, .tangent)
        vm.editFeatureScalar(id, key: .loftStartMagnitude, value: 2.5)
        settle(vm)
        XCTAssertEqual(design(vm, id)?.start.magnitude.value, 2.5)
        vm.editFeatureScalar(id, key: .loftEndMagnitude, value: 50)
        settle(vm)
        XCTAssertEqual(design(vm, id)?.end.magnitude.value, LoftDesign.maxMagnitude, "clamped to the range")
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, start + 4)

        vm.session.undo()
        settle(vm)
        XCTAssertEqual(design(vm, id)?.end.magnitude.value, 1)
        XCTAssertEqual(design(vm, id)?.start.magnitude.value, 2.5)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(design(vm, id)?.start.magnitude.value, 1)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(design(vm, id)?.start.continuity, .positional)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(design(vm, id)?.periodic, false)
    }

    func testAClosedLoftWithTwoSectionsIsRefused() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        let before = String(describing: kind(vm, id))
        vm.setFeatureOption(id, key: .loftPeriodic, toggle: true)
        XCTAssertEqual(vm.errorMessage, LoftLayout.Problem.periodicNeedsThree.message)
        XCTAssertEqual(String(describing: kind(vm, id)), before)
    }

    func testAnOldLoftStaysAsItWasUntilItsFirstEdit() throws {
        let (vm, id, _, sketches) = try lofted(through: [0, 10], designed: false)
        let options = try row(vm, id).options
        XCTAssertEqual(options.count, 3, "the same settings, at their defaults")
        XCTAssertEqual(options[0].value, .toggle(false))
        XCTAssertNil(design(vm, id), "showing the row changes nothing")

        vm.setFeatureOption(id, key: .loftEndContinuity, choice: LoftContinuity.normal.title)
        settle(vm)
        let converted = try XCTUnwrap(design(vm, id))
        XCTAssertEqual(converted.sections, [.profile(ref(sketches[0]!)), .profile(ref(sketches[10]!))])
        XCTAssertEqual(converted.end.continuity, .normal)

        vm.session.undo()
        settle(vm)
        XCTAssertNil(design(vm, id), "undo gives the old loft back")
    }

    // MARK: Editing in the Loft tool

    private func sections(_ vm: EditorViewModel) -> [LoftToolSection]? {
        vm.toolContext?.loftEdit == nil ? nil : vm.toolContext?.loftSections
    }

    func testTappingTheRowOpensTheLoftToolOnIt() throws {
        let (vm, id, body, _) = try lofted(through: [0, 10])
        vm.setFeatureOption(id, key: .loftEndContinuity, choice: LoftContinuity.normal.title)
        settle(vm)
        vm.editFeatureScalar(id, key: .loftEndMagnitude, value: 2)
        settle(vm)
        XCTAssertTrue(try row(vm, id).opensInTool, "a tap on its name is the row's")
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.mode, .pickingLoftProfiles)
        XCTAssertTrue(vm.showToolOptions, "its window is open")
        XCTAssertTrue(vm.toolHasOptions)
        XCTAssertEqual(vm.toolOutline?.editedLoft, id)
        XCTAssertEqual(vm.toolOutline?.loftSectionNames, ["Profile 1", "Profile 2"])
        XCTAssertEqual(vm.toolOutline?.loftChoices?.end, .normal)
        XCTAssertEqual(vm.loftMagnitude(.end), 2)
        XCTAssertEqual(vm.toolOutline?.booleanOverride, .newBody, "the recorded Result")
        XCTAssertEqual(vm.loftEndHandles.count, 2)
        XCTAssertNotNil(vm.loftPreviewDrawable)
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == body }, "its own result is not drawn")
        XCTAssertTrue(try row(vm, id).options.isEmpty, "the window has them")
        XCTAssertTrue(try row(vm, id).scalars.isEmpty)
        let instance = vm.toolContext?.instance
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.toolContext?.instance, instance, "a second tap does nothing")

        vm.cancelToolFromPill()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertNil(vm.toolContext)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == body }, "drawn again")
        XCTAssertFalse(try row(vm, id).options.isEmpty)
    }

    func testASettingChangedInTheToolIsOneUndoStep() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        let undoBefore = vm.session.undoStack.undoCommands.count
        vm.selectHistoryRow(id)
        vm.setLoftContinuity(.end, .normal)
        vm.setLoftMagnitude(.end, 1.5)
        XCTAssertEqual(design(vm, id)?.end.continuity, .positional, "nothing applied before Done")
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(design(vm, id)?.end.continuity, .normal)
        XCTAssertEqual(design(vm, id)?.end.magnitude.value, 1.5)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore + 1)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(design(vm, id)?.end.continuity, .positional)
    }

    func testDoneWithoutAChangeAddsNoUndoStep() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        let before = String(describing: kind(vm, id))
        let undoBefore = vm.session.undoStack.undoCommands.count
        vm.selectHistoryRow(id)
        vm.commitTool()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore)
        XCTAssertEqual(String(describing: kind(vm, id)), before)
    }

    func testASuppressedLoftIsOnlySelected() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        vm.setFeatureSuppressed(id, true)
        settle(vm)
        XCTAssertFalse(vm.beginLoftEdit(id))
        XCTAssertNotEqual(vm.mode, .pickingLoftProfiles)
        XCTAssertNil(vm.toolContext)
    }

    func testSectionsAreAddedRemovedAndReorderedAsOneEdit() throws {
        let (vm, id, body, sketches) = try lofted(through: [0, 10])
        XCTAssertEqual(vm.referenceEditLabel(id), "Edit Sections")
        XCTAssertTrue(vm.beginReferenceEdit(id))
        XCTAssertEqual(vm.mode, .pickingLoftProfiles, "the same tool")
        XCTAssertEqual(sections(vm)?.count, 2, "starts from its sections")
        XCTAssertFalse(vm.scene.profileFills.isEmpty, "highlighted")

        vm.handle(.tap(ray: down(2, -2)))   // S20, above the loft
        XCTAssertEqual(sections(vm)?.count, 3)
        vm.handle(.tap(ray: down(2, -2)))
        XCTAssertEqual(sections(vm)?.count, 2, "a second tap takes it out")
        vm.handle(.tap(ray: up(2, -2)))     // S0, from below
        XCTAssertEqual(sections(vm)?.map { $0.sketchID }, [sketches[10]!.id])
        vm.handle(.tap(ray: up(2, -2)))
        XCTAssertEqual(sections(vm)?.map { $0.sketchID }, [sketches[10]!.id, sketches[0]!.id])
        XCTAssertEqual(try XCTUnwrap(design(vm, id)).sections.count, 2, "nothing applied before Done")
        vm.handle(.tap(ray: Ray(origin: SIMD3(100, 40, 100), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.mode, .pickingLoftProfiles, "an empty tap is not Done")

        let undoBefore = vm.session.undoStack.undoCommands.count
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(design(vm, id)?.sections.compactMap(\.profileRef).map(\.sketchID),
                       [sketches[10]!.id, sketches[0]!.id])
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore + 1)
        XCTAssertNil(vm.session.lastEvalErrors[id])
        let brep = try XCTUnwrap(vm.session.document.body(with: body)?.brep)
        XCTAssertEqual(OCCTKernel.volume(brep), 160, accuracy: 0.05)

        vm.session.undo()
        settle(vm)
        XCTAssertEqual(design(vm, id)?.sections.compactMap(\.profileRef).map(\.sketchID),
                       [sketches[0]!.id, sketches[10]!.id])
    }

    /// The preview covers its middle section: a tap goes through it.
    func testAMiddleSectionIsTakenOutThroughThePreview() throws {
        let (vm, id, _, sketches) = try lofted(through: [0, 10, 20])
        XCTAssertTrue(vm.beginReferenceEdit(id))
        // Down at a slant onto S10's middle, in through the preview's side.
        let slant = Ray(origin: SIMD3(40, 12, -2), direction: simd_normalize(SIMD3(-38, -2, 0)))
        XCTAssertEqual(HitTester.pickBody(ray: slant, in: vm.scene)?.bodyID, vm.toolPreviewID, "the preview is in front")
        vm.handle(.tap(ray: slant))
        XCTAssertEqual(sections(vm)?.map { $0.sketchID }, [sketches[0]!.id, sketches[20]!.id])
        vm.handle(.tap(ray: slant))
        XCTAssertEqual(sections(vm)?.map { $0.sketchID },
                       [sketches[0]!.id, sketches[20]!.id, sketches[10]!.id])
    }

    /// Box B's top is a section; a later step used B up as a union's tool.
    func testAFaceOfABodyALaterStepUsedUpIsTakenOut() throws {
        let (vm, _, _) = try makeViewModel()
        func box(_ x: Double, _ body: BodyID) -> FeatureNode {
            var placement = Transform3D.identity
            placement.translation = SIMD3(x, -4, -2)
            return FeatureNode(name: "Box", kind: .primitive(
                spec: .box(width: 4, depth: 4, height: 4), placement: placement), outputBodyIDs: [body])
        }
        let a = BodyID(), b = BodyID()
        let boxA = box(19, a), boxB = box(22, b)
        vm.session.recordAndRebuild([boxA, boxB], title: "Boxes") {}
        settle(vm)
        let s10 = square(10, u: 40)
        vm.session.perform(AddSketchCommand(sketch: s10))
        let body = try XCTUnwrap(vm.session.document.body(with: b))
        let hit = try XCTUnwrap(HitTester.pickBody(ray: down(23, -2), in: vm.scene))
        XCTAssertEqual(hit.bodyID, b)
        let top = try XCTUnwrap(vm.planarFaceRef(on: body, seedTriangle: hit.triangleIndex,
                                                 bodyRef: BodyRef(producer: boxB.id, bodyID: b)))
        let loft = FeatureNode(name: "Loft", kind: .designedLoft(
            LoftDesign(sections: [.face(top), .profile(ref(s10, u: 40))]),
            boolean: BooleanIntent(op: .newBody, resolvedTargets: [])), outputBodyIDs: [BodyID()])
        let union = FeatureNode(name: "Union", kind: .boolean(
            kind: .union, target: BodyRef(producer: boxA.id, bodyID: a),
            tools: [BodyRef(producer: boxB.id, bodyID: b)]), outputBodyIDs: [a])
        vm.session.recordAndRebuild([loft, union], title: "Loft and union") {}
        settle(vm)
        XCTAssertNil(vm.session.lastEvalErrors[loft.id])
        XCTAssertNil(vm.session.document.body(with: b), "used up by the union")

        XCTAssertTrue(vm.beginReferenceEdit(loft.id))
        XCTAssertEqual(sections(vm)?.count, 2)
        vm.handle(.tap(ray: down(23, -2)))
        XCTAssertEqual(sections(vm)?.count, 1, "B's top is out")
        XCTAssertNil(vm.notice)
        vm.handle(.tap(ray: down(23, -2)))
        XCTAssertEqual(sections(vm)?.last?.bodyID, b, "and back in")
        vm.handle(.tap(ray: down(18, -2)))
        XCTAssertEqual(sections(vm)?.last?.bodyID, a, "A is still picked where it was")
        XCTAssertEqual(sections(vm)?.count, 3)
    }

    /// A cutter a later step used up is not on screen: it covers nothing.
    func testAUsedUpCutterDoesNotCoverTheFaceBehindIt() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        let plate = BodyID(), cutter = BodyID()
        func box(_ y: Double, _ width: Double, _ body: BodyID) -> FeatureNode {
            var placement = Transform3D.identity
            placement.translation = SIMD3(30, y, -2)
            return FeatureNode(name: "Box", kind: .primitive(
                spec: .box(width: width, depth: width, height: 4), placement: placement), outputBodyIDs: [body])
        }
        // Plate top at y 0; the cutter sticks out of it, up to y 2.
        let plateNode = box(-4, 10, plate), cutterNode = box(-2, 4, cutter)
        let loft = try XCTUnwrap(vm.session.document.features.node(id))
        let second = FeatureNode(name: "Loft 2", kind: loft.kind, outputBodyIDs: [BodyID()])
        let cut = FeatureNode(name: "Cut", kind: .boolean(
            kind: .subtract, target: BodyRef(producer: plateNode.id, bodyID: plate),
            tools: [BodyRef(producer: cutterNode.id, bodyID: cutter)]), outputBodyIDs: [plate])
        vm.session.recordAndRebuild([plateNode, cutterNode, second, cut], title: "Pocket") {}
        settle(vm)
        XCTAssertNil(vm.session.document.body(with: cutter))
        XCTAssertTrue(vm.beginReferenceEdit(second.id))
        XCTAssertNotNil(vm.toolContext?.loftEdit?.before.bodies[cutter])
        vm.handle(.tap(ray: down(30, -2)))
        XCTAssertEqual(sections(vm)?.last?.bodyID, plate)
        XCTAssertEqual(sections(vm)?.count, 3)
    }

    func testChangingAnotherLoftsSettingsClosesTheEdit() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        let loft = try XCTUnwrap(vm.session.document.features.node(id))
        let second = FeatureNode(name: "Loft 2", kind: loft.kind, outputBodyIDs: [BodyID()])
        vm.session.recordAndRebuild([second], title: "Loft") {}
        settle(vm)
        XCTAssertTrue(vm.beginReferenceEdit(second.id))
        vm.setLoftContinuity(id, .end, title: LoftContinuity.normal.title)
        settle(vm)
        XCTAssertNil(vm.toolContext, "it may hold what the other loft made")
        XCTAssertEqual(vm.mode, .idle)
    }

    func testAnUndoDuringTheEditLeavesNoStaleSections() throws {
        let (vm, id, _, sketches) = try lofted(through: [0, 10])
        let sketch = sketches[10]!, before = sketch.entities[0]
        vm.session.perform(UpdateSketchEntityCommand(
            sketchID: sketch.id, before: before,
            after: .rect(id: before.id, min: SIMD2(0, 0), max: SIMD2(6, 4))))
        settle(vm)
        func width(_ vm: EditorViewModel) -> Double? {
            sections(vm)?.last?.input.profile.loop.map(\.x).max()
        }
        XCTAssertTrue(vm.beginReferenceEdit(id))
        XCTAssertEqual(try XCTUnwrap(width(vm)), 6, accuracy: 1e-9)
        vm.undo()
        settle(vm)
        XCTAssertNil(vm.toolContext, "the edit held the old shape: closed")
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.beginReferenceEdit(id))
        XCTAssertEqual(try XCTUnwrap(width(vm)), 4, accuracy: 1e-9)
        vm.undo()
        settle(vm)
        XCTAssertNil(vm.session.document.features.node(id))
        XCTAssertNil(vm.toolContext, "its loft is gone")
        XCTAssertNotEqual(vm.mode, .pickingLoftProfiles)
    }

    func testDeletingTheRowEndsTheEdit() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        vm.selectHistoryRow(id)
        vm.deleteFeature(id)
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(vm.mode, .idle)
    }

    func testDeletingASectionsSketchEndsTheEdit() throws {
        let (vm, id, _, sketches) = try lofted(through: [0, 10])
        vm.selectHistoryRow(id)
        vm.deleteItem(.sketch(sketches[20]!.id))
        XCTAssertNotNil(vm.toolContext?.loftEdit, "not one of its sections")
        vm.deleteItem(.sketch(sketches[10]!.id))
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(vm.mode, .idle)
    }

    func testTappingTheRowWhileSketchingFinishesTheSketchFirst() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        vm.beginSketch(on: .offsetGround(y: 30), tool: .line)
        XCTAssertTrue(vm.mode.isSketching)
        XCTAssertEqual(vm.session.document.sketches.count, 4)
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.mode, .pickingLoftProfiles)
        XCTAssertEqual(vm.toolContext?.loftEdit?.featureID, id)
        XCTAssertEqual(vm.session.document.sketches.count, 3, "the empty sketch is gone")
    }

    func testCancelLeavesEverythingAsItWas() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        let before = String(describing: kind(vm, id))
        let undoBefore = vm.session.undoStack.undoCommands.count
        XCTAssertTrue(vm.beginReferenceEdit(id))
        vm.handle(.tap(ray: down(2, -2)))
        vm.setLoftPeriodic(true)
        XCTAssertEqual(sections(vm)?.count, 3)
        vm.cancelToolFromPill()
        XCTAssertEqual(vm.mode, .idle, "not back to an extrude")
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(String(describing: kind(vm, id)), before)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore)
    }

    func testFewerThanTwoSectionsAreRefusedWithTheReason() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        let before = String(describing: kind(vm, id))
        XCTAssertTrue(vm.beginReferenceEdit(id))
        vm.handle(.tap(ray: up(2, -2)))
        XCTAssertEqual(sections(vm)?.count, 1)
        vm.commitTool()
        XCTAssertEqual(vm.errorMessage, LoftLayout.Problem.tooFewSections.message)
        XCTAssertEqual(String(describing: kind(vm, id)), before)
        XCTAssertEqual(vm.mode, .pickingLoftProfiles, "still editing, to fix it")
        XCTAssertEqual(vm.toolOutline?.editedLoft, id)
    }

    func testAFaceOfTheLoftOrOfALaterBodyIsRefused() throws {
        let (vm, id, _, _) = try lofted(through: [0, 10])
        // A box made after the loft, over x 10…14.
        let later = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(12, 2, -2)
        vm.session.recordAndRebuild([FeatureNode(
            name: "Box", kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: placement),
            outputBodyIDs: [later])], title: "Box") {}
        settle(vm)
        XCTAssertTrue(vm.beginReferenceEdit(id))

        // The loft's own side, square on from +z: no sketch lies across it.
        vm.handle(.tap(ray: Ray(origin: SIMD3(2, 5, 40), direction: SIMD3(0, 0, -1))))
        XCTAssertEqual(vm.notice, EditorViewModel.loftCycleNotice)
        XCTAssertEqual(sections(vm)?.count, 2)

        vm.notice = nil
        vm.handle(.tap(ray: down(12, -2)))
        XCTAssertEqual(vm.notice, EditorViewModel.loftCycleNotice, "made after the loft")
        XCTAssertEqual(sections(vm)?.count, 2)
    }

    /// A 4-cube with its top at y 0 over x 20…24, z -4…0, a square at y 10
    /// over x 26…30, and a loft from the top face to the square that joined
    /// the cube.
    func testAFaceOnTheBodyTheLoftJoinedResolvesAgainstThatBodyBeforeTheLoft() throws {
        let (vm, _, _) = try makeViewModel()
        let box = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(22, -4, -2)
        vm.session.recordAndRebuild([FeatureNode(
            name: "Box", kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: placement),
            outputBodyIDs: [box])], title: "Box") {}
        settle(vm)
        let s10 = square(10, u: 26)
        vm.session.perform(AddSketchCommand(sketch: s10))
        let s20 = square(20, u: 26)
        vm.session.perform(AddSketchCommand(sketch: s20))

        let cube = try XCTUnwrap(vm.session.document.body(with: box))
        let hit = try XCTUnwrap(HitTester.pickBody(ray: down(22, -2), in: vm.scene))
        XCTAssertEqual(hit.bodyID, box)
        let boxNode = try XCTUnwrap(vm.session.document.features.nodes.first)
        let top = try XCTUnwrap(vm.planarFaceRef(on: cube, seedTriangle: hit.triangleIndex,
                                                 bodyRef: BodyRef(producer: boxNode.id, bodyID: box)))
        let design = LoftDesign(sections: [.face(top), .profile(ref(s10, u: 26))])
        let loft = FeatureNode(name: "Loft", kind: .designedLoft(design, boolean: BooleanIntent(
            op: .union, resolvedTargets: [BodyRef(producer: boxNode.id, bodyID: box)])), outputBodyIDs: [BodyID()])
        vm.session.recordAndRebuild([loft], title: "Loft") {}
        settle(vm)
        XCTAssertNil(vm.session.lastEvalErrors[loft.id])
        let joined = try XCTUnwrap(vm.session.document.body(with: box)?.brep)
        XCTAssertEqual(OCCTKernel.volume(joined), 64 + 160, accuracy: 0.05)

        XCTAssertTrue(vm.beginReferenceEdit(loft.id))
        XCTAssertEqual(vm.toolOutline?.booleanOverride, .union, "as recorded")
        XCTAssertEqual(sections(vm)?.count, 2, "the face resolves on the cube before the loft")
        XCTAssertEqual(sections(vm)?.first?.bodyID, box)
        let drawn = try XCTUnwrap(vm.scene.bodies.first { $0.id == box })
        XCTAssertEqual(drawn.meshRevision, vm.toolContext?.loftEdit?.before.bodies[box]?.meshRevision,
                       "the joined body is drawn as it was before the loft")
        vm.handle(.tap(ray: down(22, -2)))
        XCTAssertEqual(sections(vm)?.count, 1, "the face it already had: out")
        vm.handle(.tap(ray: down(22, -2)))
        XCTAssertEqual(sections(vm)?.last?.bodyID, box, "and back in, last")
        vm.handle(.tap(ray: down(28, -2)))  // S20 over the square at y 10
        XCTAssertEqual(sections(vm)?.count, 3)
        vm.handle(.tap(ray: down(28, -2)))
        XCTAssertEqual(sections(vm)?.count, 2)
        vm.commitTool()
        settle(vm)
        XCTAssertNil(vm.errorMessage)
        guard case let .loft(_, boolean, edited?)? = kind(vm, loft.id) else { return XCTFail("a designed loft") }
        XCTAssertEqual(boolean.op, .union, "the Result stays as recorded")
        XCTAssertNotNil(edited.sections[0].profileRef)
        XCTAssertNotNil(edited.sections[1].faceRef)
        XCTAssertNil(vm.session.lastEvalErrors[loft.id])
        let rejoined = try XCTUnwrap(vm.session.document.body(with: box)?.brep)
        XCTAssertEqual(OCCTKernel.volume(rejoined), 64 + 160, accuracy: 0.05)
    }

    func testAnOldLoftIsConvertedByASectionEdit() throws {
        let (vm, id, _, sketches) = try lofted(through: [0, 10], designed: false)
        XCTAssertTrue(vm.beginReferenceEdit(id))
        vm.commitTool()
        settle(vm)
        XCTAssertNil(design(vm, id), "Done with the same sections changes nothing")

        XCTAssertTrue(vm.beginReferenceEdit(id))
        vm.handle(.tap(ray: down(2, -2)))
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(design(vm, id)?.sections.compactMap(\.profileRef).map(\.sketchID),
                       [sketches[0]!.id, sketches[10]!.id, sketches[20]!.id])
    }

    // MARK: Warning

    #if DEBUG
    func testAMeshLoftWarnsOnItsRowThroughUndoRedoAndReopenUntilItBuildsExact() throws {
        LoftSolidKit.debugForceKernelFailure = true
        let (vm, id, _, _) = try lofted(through: [0, 10])
        var shown = try row(vm, id)
        XCTAssertFalse(shown.hasError)
        XCTAssertEqual(shown.warningText, LoftSolidKit.meshFallbackWarning)

        vm.session.undo()
        settle(vm)
        XCTAssertNil(vm.historyRows.first { $0.id == id })
        vm.session.redo()
        settle(vm)
        waitUntil("the warning comes back") { vm.session.lastEvalWarnings[id] != nil }
        shown = try row(vm, id)
        XCTAssertEqual(shown.warningText, LoftSolidKit.meshFallbackWarning)

        vm.session.save()
        let reopened = EditorViewModel(project: vm.session.project, modelContext: vm.session.modelContext)
        Self.retained.append(reopened)
        waitUntil("the reopened document replays") { reopened.session.lastEvalWarnings[id] != nil }
        XCTAssertEqual(try row(reopened, id).warningText, LoftSolidKit.meshFallbackWarning)

        LoftSolidKit.debugForceKernelFailure = false
        vm.setLoftMagnitude(id, .end, 2)
        settle(vm)
        XCTAssertNil(vm.session.lastEvalWarnings[id])
        XCTAssertNil(try row(vm, id).warningText)
    }
    #endif
}
