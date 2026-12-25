//
//  HistoryStepEditTests.swift
//  modlr3dTests
//
//  Extrude, Revolve and Sweep steps reopened in their own tool from History:
//  opened with what they recorded, their result taken away, and Done written
//  into the same step as one undo step, never as a new one.
//

import SwiftData
import XCTest
import simd
@testable import modlr3d

@MainActor
final class HistoryStepEditTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        waitUntil("in-flight jobs finish") {
            EditorViewModel.SweepPreviewDebug.jobsInFlight == 0
                && EditorViewModel.RevolvePreviewDebug.jobsInFlight == 0
                && EditorViewModel.LoftPreviewDebug.jobsInFlight == 0
        }
        EditorViewModel.SweepPreviewDebug.reset()
        EditorViewModel.RevolvePreviewDebug.reset()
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

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Step Edit")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func settle(_ vm: EditorViewModel) {
        // A Done may first wait for the kernel's answer.
        waitUntil("rebuilt") {
            !vm.isComputingRevolveCommit && !vm.isComputingSweepCommit && !vm.session.isRebuildPending
        }
    }

    private func kind(_ vm: EditorViewModel, _ id: FeatureID) -> FeatureKind? {
        vm.session.document.features.node(id)?.kind
    }

    private func encoded(_ vm: EditorViewModel, _ id: FeatureID) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return vm.session.document.features.node(id).flatMap { try? encoder.encode($0) }
    }

    private var nodes: (EditorViewModel) -> Int { { $0.session.document.features.nodes.count } }

    private func ref(_ sketch: Sketch, entity: Int = 0, seed: SIMD2<Double>) -> ProfileRef {
        ProfileRef(sketchID: sketch.id, entityIDs: [sketch.entities[entity].id], holeEntityIDs: [],
                   seedPoint: seed)
    }

    private func record(_ vm: EditorViewModel, _ node: FeatureNode) {
        vm.session.recordAndRebuild([node], title: node.name) {}
        settle(vm)
        XCTAssertNil(vm.session.lastEvalErrors[node.id], "\(node.name) builds")
    }

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 40, Float(z)), direction: SIMD3(0, -1, 0))
    }

    private func distance(_ vm: EditorViewModel, _ id: FeatureID) -> Expr? {
        guard case let .extrude(_, _, distance, _, _, _)? = kind(vm, id) else { return nil }
        return distance
    }

    // MARK: Fixtures

    struct Extruded {
        var vm: EditorViewModel
        var sketch: Sketch
        var base: FeatureID
        var baseBody: BodyID
        var top: FeatureID
    }

    /// A 4 x 4 square (with a second square beside it, unused) extruded 5
    /// up, and a square on its top joined to it 3 more.
    private func extruded(formula: String? = nil) throws -> Extruded {
        let vm = try makeViewModel()
        let sketch = Sketch(name: "Base", plane: .offsetGround(y: 0), entities: [
            .rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(4, 4)),
            .rect(id: UUID(), min: SIMD2(6, 0), max: SIMD2(10, 4)),
        ])
        let lid = Sketch(name: "Lid", plane: .offsetGround(y: 5),
                         entities: [.rect(id: UUID(), min: SIMD2(1, 1), max: SIMD2(3, 3))])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        vm.session.perform(AddSketchCommand(sketch: lid))
        let body = BodyID()
        let base = FeatureNode(name: "Extrude", kind: .extrude(
            profile: ref(sketch, seed: SIMD2(2, 2)), plane: PlaneRef(source: .sketch(sketch.id)),
            distance: Expr(value: 5, formula: formula), symmetric: false,
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []), extraProfiles: []),
            outputBodyIDs: [body])
        record(vm, base)
        let top = FeatureNode(name: "Extrude", kind: .extrude(
            profile: ref(lid, seed: SIMD2(2, 2)), plane: PlaneRef(source: .sketch(lid.id)),
            distance: Expr(value: 3), symmetric: false,
            boolean: BooleanIntent(op: .union, resolvedTargets: [BodyRef(producer: base.id, bodyID: body)]),
            extraProfiles: []),
            outputBodyIDs: [body])
        record(vm, top)
        return Extruded(vm: vm, sketch: sketch, base: base.id, baseBody: body, top: top.id)
    }

    // MARK: Extrude

    func testAnExtrudeRowOpensTheExtrudeToolOnTheStep() throws {
        let f = try extruded()
        let vm = f.vm
        XCTAssertTrue(EditorViewModel.reopensInTool(try XCTUnwrap(kind(vm, f.base))))
        vm.selectHistoryRow(f.top)
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertTrue(vm.showToolOptions)
        XCTAssertEqual(vm.toolOutline?.editedStep, f.top)
        XCTAssertEqual(vm.toolContext?.distance, 3)
        XCTAssertEqual(vm.toolContext?.booleanOverride, .union, "the recorded Result")
        XCTAssertNotNil(vm.toolContext?.preview)
        // The body shows as it was before the join, not with it.
        let edit = try XCTUnwrap(vm.toolContext?.stepEdit)
        XCTAssertTrue(edit.affected.contains(f.baseBody), "its boolean target")
        let drawn = try XCTUnwrap(vm.sceneBodies.first { $0.id == f.baseBody })
        XCTAssertEqual(drawn.meshRevision, edit.before.bodies[f.baseBody]?.meshRevision)
        XCTAssertTrue(vm.stepEditSketchIDs.contains(try XCTUnwrap(vm.toolContext?.sketchID)),
                      "its sketch is shown even when hidden")
        XCTAssertEqual(vm.historySelection, f.top)
    }

    func testChangingTheDistanceEditsTheSameStepInOneUndo() throws {
        let f = try extruded()
        let vm = f.vm
        let count = nodes(vm), undo = vm.session.undoStack.undoCommands.count
        let outputs = vm.session.document.features.node(f.base)?.outputBodyIDs
        vm.selectHistoryRow(f.base)
        vm.setExtrudeDistance(7)
        vm.commitTool()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(nodes(vm), count, "no step added")
        XCTAssertEqual(distance(vm, f.base)?.value, 7)
        XCTAssertEqual(vm.session.document.features.node(f.base)?.outputBodyIDs, outputs)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo + 1)
        XCTAssertNil(vm.session.lastEvalErrors[f.top], "the join built on it still rebuilds")
        if case let .extrude(_, _, _, _, boolean, _)? = kind(vm, f.top) {
            XCTAssertEqual(boolean.op, .union)
        }
        XCTAssertEqual(vm.historySelection, f.base, "the row stays selected")
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(distance(vm, f.base)?.value, 5)
        XCTAssertTrue(vm.beginExtrudeEdit(f.base), "the row reopens")
    }

    func testTheJoinKeepsItsTargetsAndResultWhenEdited() throws {
        let f = try extruded()
        let vm = f.vm
        let before = kind(vm, f.top).flatMap(\.toolBoolean)
        vm.selectHistoryRow(f.top)
        vm.setBooleanOverride(.subtract)
        XCTAssertEqual(vm.toolContext?.booleanOverride, .union, "the Result is fixed")
        vm.setExtrudeDistance(4)
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(kind(vm, f.top).flatMap(\.toolBoolean), before)
        XCTAssertEqual(distance(vm, f.top)?.value, 4)
    }

    func testCancelLeavesTheStepAsItWas() throws {
        let f = try extruded()
        let vm = f.vm
        let before = encoded(vm, f.base)
        let undo = vm.session.undoStack.undoCommands.count
        vm.selectHistoryRow(f.base)
        vm.setExtrudeDistance(9)
        vm.cancelToolFromPill()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(encoded(vm, f.base), before)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo)
        XCTAssertEqual(vm.historySelection, f.base)
    }

    func testDoneWithoutAChangeAddsNoUndoStep() throws {
        let f = try extruded()
        let vm = f.vm
        let before = encoded(vm, f.base)
        let undo = vm.session.undoStack.undoCommands.count
        vm.selectHistoryRow(f.base)
        vm.commitTool()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(encoded(vm, f.base), before)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo)
    }

    func testSymmetricAndAnExtraProfile() throws {
        let f = try extruded()
        let vm = f.vm
        vm.selectHistoryRow(f.base)
        vm.setExtrudeSymmetric(true)
        vm.handle(.tap(ray: down(8, -2)))   // the second square of its sketch
        XCTAssertEqual(vm.toolContext?.pickedProfiles.count, 2)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.base)
        vm.commitTool()
        settle(vm)
        guard case let .extrude(_, _, _, symmetric, _, extras)? = kind(vm, f.base) else {
            return XCTFail("still an extrude")
        }
        XCTAssertTrue(symmetric)
        XCTAssertEqual(extras.count, 1)
        XCTAssertEqual(extras.first?.entityIDs, [f.sketch.entities[1].id])
    }

    func testDoneWithNoProfileSaysSoAndKeepsTheStep() throws {
        let f = try extruded()
        let vm = f.vm
        let before = encoded(vm, f.base)
        vm.selectHistoryRow(f.base)
        vm.toolContext?.pickedProfiles = []
        vm.commitStepEdit()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.base, "still open to pick one")
        vm.cancelTool()
        XCTAssertEqual(encoded(vm, f.base), before)
    }

    /// The step's own old result is not there to extrude up to.
    func testTheEndNeverMeasuresTheStepsOwnResult() throws {
        let f = try extruded()
        f.vm.selectHistoryRow(f.base)
        XCTAssertFalse(f.vm.extrudeEndAvailable(.throughAll), "nothing else is ahead")
        XCTAssertNil(f.vm.resolveExtrudeEnd(.throughAll))
        XCTAssertEqual(f.vm.toolContext?.distance, 5)
    }

    func testAVariableDrivenDistanceStaysDrivenWhenUntouched() throws {
        let f = try extruded(formula: "h")
        let vm = f.vm
        vm.selectHistoryRow(f.base)
        vm.setExtrudeSymmetric(true)
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(distance(vm, f.base)?.formula, "h")
    }

    func testATypedValueInThePillCommitsToTheSameStep() throws {
        let f = try extruded()
        let vm = f.vm
        let count = nodes(vm)
        vm.selectHistoryRow(f.base)
        vm.commitExtrudeArrowEdit("8")
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(nodes(vm), count)
        XCTAssertEqual(distance(vm, f.base)?.value ?? 0,
                       AppSettings.shared.unit.mm(fromDisplay: 8), accuracy: 1e-9)
    }

    func testAnotherRowMidEditLeavesTheFirstUnchanged() throws {
        let f = try extruded()
        let vm = f.vm
        let before = encoded(vm, f.base)
        vm.selectHistoryRow(f.base)
        vm.setExtrudeDistance(9)
        vm.selectHistoryRow(f.top)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.top)
        XCTAssertEqual(vm.toolContext?.distance, 3)
        vm.cancelToolFromPill()
        settle(vm)
        XCTAssertEqual(encoded(vm, f.base), before)
    }

    func testASkippedOrRolledBackStepDoesNotOpen() throws {
        let f = try extruded()
        let vm = f.vm
        vm.setFeatureSuppressed(f.top, true)
        settle(vm)
        XCTAssertFalse(vm.beginExtrudeEdit(f.top))
        vm.selectHistoryRow(f.top)
        XCTAssertNil(vm.toolContext?.stepEdit)
        vm.setFeatureSuppressed(f.top, false)
        settle(vm)
        vm.rollbackToFeature(f.base)
        settle(vm)
        if let cut = vm.session.document.features.rollbackIndex,
           let index = vm.session.document.features.index(of: f.top), index >= cut {
            XCTAssertFalse(vm.beginExtrudeEdit(f.top))
        }
    }

    func testAHiddenSketchInTheWayNeverTakesAProfileTap() throws {
        let f = try extruded()
        let vm = f.vm
        // Nearer the eye than the edited sketch, over its second square.
        var over = Sketch(name: "Over", plane: .offsetGround(y: 8),
                          entities: [.rect(id: UUID(), min: SIMD2(5, -9), max: SIMD2(11, 9))])
        over.isHidden = true
        vm.session.perform(AddSketchCommand(sketch: over))
        vm.selectHistoryRow(f.base)
        let spot = f.sketch.plane.toWorld(SIMD2(8, 2))
        vm.toggleStepEditProfile(ray: down(spot.x, spot.z))
        XCTAssertEqual(vm.toolContext?.pickedProfiles.count, 2, "the second square joined")
        vm.toggleStepEditProfile(ray: down(spot.x, spot.z))
        XCTAssertEqual(vm.toolContext?.pickedProfiles.count, 1, "and left again")
        vm.cancelTool()
    }

    func testAStepWhoseToolCannotOpenKeepsItsFieldsUntilItCan() throws {
        let f = try extruded()
        let vm = f.vm
        func row() throws -> EditorViewModel.FeatureRow {
            try XCTUnwrap(vm.historyRows.first { $0.id == f.base })
        }
        let recorded = try XCTUnwrap(kind(vm, f.base))
        // Its sketch is gone.
        vm.session.editFeature(f.base, to: .extrude(
            profile: ProfileRef(sketchID: SketchID(), entityIDs: [], holeEntityIDs: [], seedPoint: .zero),
            plane: PlaneRef(source: .ground), distance: Expr(value: 5), symmetric: false,
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []), extraProfiles: [])) {}
        settle(vm)
        vm.selectHistoryRow(f.base)
        XCTAssertNil(vm.toolContext, "no tool to open")
        XCTAssertEqual(vm.historySelection, f.base)
        XCTAssertFalse(try row().opensInTool)
        XCTAssertFalse(try row().scalars.isEmpty)
        vm.editFeatureScalar(f.base, key: .primary, value: 7)
        settle(vm)
        XCTAssertEqual(distance(vm, f.base)?.value, 7, "its distance can still be changed")

        vm.session.editFeature(f.base, to: recorded) {}
        settle(vm)
        vm.selectHistoryRow(f.base)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.base, "repaired, a tap opens it again")
        XCTAssertTrue(try row().opensInTool)
        vm.cancelTool()
    }

    func testTheRailNeverTurnsTheStepIntoAnotherTool() throws {
        let f = try extruded()
        let vm = f.vm
        let count = nodes(vm)
        vm.selectHistoryRow(f.base)
        vm.returnToProfileExtrude()
        vm.beginRevolveAxisPick()
        vm.beginSweepPathPick()
        vm.beginLoftProfilePick()
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.base)
        vm.setExtrudeDistance(6)
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(nodes(vm), count)
        XCTAssertEqual(distance(vm, f.base)?.value, 6)
    }

    func testTheAxisToolClosesAnOpenExtrudeStep() throws {
        let f = try extruded()
        let vm = f.vm
        let before = encoded(vm, f.base)
        vm.selectHistoryRow(f.base)
        vm.setExtrudeDistance(6)
        vm.beginAxisTool()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertNil(vm.openStepID)
        XCTAssertEqual(vm.mode, .pickingAxisReferences)
        XCTAssertEqual(encoded(vm, f.base), before)
    }

    func testPatternFromAnOpenExtrudeStepStillTakesItsProfile() throws {
        let f = try extruded()
        let vm = f.vm
        vm.selectHistoryRow(f.base)
        vm.beginPattern()
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(vm.mode, .patterning)
        XCTAssertEqual(vm.patternState?.sketchID, f.sketch.id)
        vm.cancelPattern()
        settle(vm)
    }

    func testUndoWhileEditingClosesTheEdit() throws {
        let f = try extruded()
        let vm = f.vm
        let count = nodes(vm)
        vm.selectHistoryRow(f.top)
        vm.undo()
        settle(vm)
        XCTAssertNil(vm.toolContext?.stepEdit)
        vm.commitTool()
        settle(vm)
        XCTAssertLessThanOrEqual(nodes(vm), count)
    }

    func testADraftExtrudeHasNoTool() {
        let id = SketchID()
        let ref = ProfileRef(sketchID: id, entityIDs: [], holeEntityIDs: [], seedPoint: nil)
        let draft = FeatureKind.draftExtrude(
            profile: ref, plane: PlaneRef(source: .sketch(id)), distance: Expr(value: 1),
            taperAngle: Expr(value: 5), symmetric: false,
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []))
        XCTAssertFalse(EditorViewModel.reopensInTool(draft))
    }

    func testARowTappedWhileItsEditRebuildsOpensWithTheNewValues() throws {
        let f = try extruded()
        let vm = f.vm
        vm.selectHistoryRow(f.base)
        vm.setExtrudeDistance(7)
        vm.commitTool()
        XCTAssertTrue(vm.session.isRebuildPending)
        XCTAssertEqual(distance(vm, f.base)?.value, 5, "not in the step yet")
        vm.selectHistoryRow(f.base)
        XCTAssertEqual(vm.historySelection, f.base, "the row answers at once")
        XCTAssertNil(vm.toolContext, "never the old value")
        waitUntil("opened") { vm.toolContext != nil }
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.base)
        XCTAssertEqual(vm.toolContext?.distance, 7)
        vm.setExtrudeSymmetric(true)
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(distance(vm, f.base)?.value, 7, "the first edit is kept")
    }

    func testARowWaitingToOpenGivesWayToWhatIsDoneMeanwhile() throws {
        let f = try extruded()
        let vm = f.vm
        func edit(_ value: Double) {
            vm.selectHistoryRow(f.base)
            vm.setExtrudeDistance(value)
            vm.commitTool()
            XCTAssertTrue(vm.session.isRebuildPending)
        }
        edit(7)
        vm.selectHistoryRow(f.base)
        vm.selectHistoryRow(f.top)
        waitUntil("opened") { vm.toolContext != nil }
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.top, "the last row tapped")
        vm.cancelTool()

        edit(8)
        vm.selectHistoryRow(f.base)
        vm.selection = []
        vm.mode = .idle
        settle(vm)
        let later = Date.now.addingTimeInterval(0.1)
        waitUntil("the wait is over") { Date.now > later }
        XCTAssertNil(vm.toolContext, "tapped away: nothing opens")
        XCTAssertEqual(distance(vm, f.base)?.value, 8)
    }

    func testABodyMergedByTheStepOrLaterIsDrawnWhileItIsEdited() throws {
        let f = try extruded()
        let vm = f.vm
        func box(_ x: Double) -> (node: FeatureNode, body: BodyID) {
            var placement = Transform3D.identity
            placement.translation = SIMD3(x, 0, -2)
            let body = BodyID()
            return (FeatureNode(name: "Box", kind: .primitive(
                spec: .box(width: 4, depth: 4, height: 4), placement: placement), outputBodyIDs: [body]), body)
        }
        let merged = box(5), inner = box(8), apart = box(40), other = box(43)
        let lid = Sketch(name: "Rib", plane: .offsetGround(y: 8),
                         entities: [.rect(id: UUID(), min: SIMD2(1.5, 1.5), max: SIMD2(2.5, 2.5))])
        vm.session.perform(AddSketchCommand(sketch: lid))
        let base = BodyRef(producer: f.top, bodyID: f.baseBody)
        let rib = FeatureNode(name: "Rib", kind: .extrude(
            profile: ref(lid, seed: SIMD2(2, 2)), plane: PlaneRef(source: .sketch(lid.id)),
            distance: Expr(value: 1), symmetric: false,
            boolean: BooleanIntent(op: .union, resolvedTargets: [base]), extraProfiles: []),
            outputBodyIDs: [f.baseBody])
        func union(_ target: BodyRef, _ tool: (node: FeatureNode, body: BodyID)) -> FeatureNode {
            FeatureNode(name: "Union", kind: .boolean(
                kind: .union, target: target, tools: [BodyRef(producer: tool.node.id, bodyID: tool.body)]),
                outputBodyIDs: [target.bodyID])
        }
        vm.session.recordAndRebuild([
            merged.node, inner.node, apart.node, other.node, rib,
            union(BodyRef(producer: merged.node.id, bodyID: merged.body), inner), union(base, merged),
            union(BodyRef(producer: apart.node.id, bodyID: apart.body), other),
        ], title: "Merge") {}
        settle(vm)
        XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "\(vm.session.lastEvalErrors)")
        XCTAssertNil(vm.session.document.body(with: merged.body), "used up by the union")
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == merged.body })

        vm.selectHistoryRow(rib.id)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, rib.id)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == merged.body }, "drawn as it was before the step")
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == inner.body }, "and what was merged into it first")
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == other.body }, "a merge of other bodies stays merged")
        vm.cancelTool()
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == merged.body })

        // Rolled back to before the last merge into the base, the first merge
        // still stands and is drawn as it is.
        let first = try XCTUnwrap(vm.session.document.features.nodes.first { $0.name == "Union" }).id
        vm.rollbackToFeature(first)
        settle(vm)
        XCTAssertNotNil(vm.session.document.body(with: merged.body))
        vm.selectHistoryRow(rib.id)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, rib.id)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == merged.body })
        XCTAssertFalse(vm.scene.bodies.contains { $0.id == inner.body }, "already part of it")
        vm.cancelTool()
    }

    /// Which bodies a step affects and which are merged away, as plain values.
    func testAffectedAndAbsorbedBodiesFollowTheLaterSteps() {
        let owner = FeatureID()
        func ref(_ id: BodyID) -> BodyRef { BodyRef(producer: owner, bodyID: id) }
        func combine(_ kind: BooleanKind, _ target: BodyID, _ tool: BodyID) -> FeatureNode {
            FeatureNode(name: "Step", kind: .boolean(kind: kind, target: ref(target), tools: [ref(tool)]),
                        outputBodyIDs: [target])
        }
        let base = BodyID(), merged = BodyID(), inner = BodyID(), cutter = BodyID()
        let far = BodyID(), farTool = BodyID(), copy = BodyID()
        let step = FeatureNode(name: "Box", kind: .primitive(
            spec: .box(width: 1, depth: 1, height: 1), placement: .identity), outputBodyIDs: [base])
        let mirror = FeatureNode(name: "Mirror", kind: .mirror(
            body: ref(base), plane: PlaneRef(source: .ground), keepOriginal: true), outputBodyIDs: [copy])
        let nodes = [step, combine(.union, merged, inner), combine(.union, base, merged),
                     combine(.subtract, base, cutter), combine(.union, far, farTool), mirror]
        var document = DesignDocument()
        document.features = FeatureGraph(nodes: nodes)
        let affected = EditorViewModel.stepAffectedBodies(step.id, in: document.features)
        XCTAssertEqual(affected, [base, copy])
        func absorbed() -> Set<BodyID> {
            EditorViewModel.stepAbsorbedBodies(step.id, affected: affected, in: document)
        }
        XCTAssertTrue(absorbed().isSuperset(of: [merged, inner]), "through the merged body too")
        XCTAssertTrue(absorbed().isDisjoint(with: [cutter, far, farTool]), "not a cutter, nor another merge")
        document.features.rollbackIndex = 2
        XCTAssertTrue(absorbed().isDisjoint(with: [merged, inner]), "rolled back to before the merge")
    }

    func testAnUnchangedNumberKeepsItsFormula() {
        let driven = Expr(value: 3, formula: "size")
        XCTAssertEqual(driven.setting(3), driven)
        XCTAssertEqual(driven.setting(4), Expr(value: 4))
    }

    func testABodyTheStepReadIsStillFoundOnceItIsUsedUpElsewhere() {
        let read = BodyID(), into = BodyID(), made = BodyID()
        let owner = FeatureID()
        let face = FaceRef(body: BodyRef(producer: owner, bodyID: read), creator: owner,
                           role: .derived(index: 0), signature: FaceSignature(
                               kind: .planar, normal: SIMD3(0, 1, 0), centroid: .zero, area: 1, planeOffset: 0))
        let loft = FeatureNode(name: "Loft", kind: .loft(
            sections: [], boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
            design: LoftDesign(sections: [.face(face)])), outputBodyIDs: [made])
        let union = FeatureNode(name: "Union", kind: .boolean(
            kind: .union, target: BodyRef(producer: owner, bodyID: into),
            tools: [BodyRef(producer: owner, bodyID: read)]), outputBodyIDs: [into])
        var document = DesignDocument()
        document.features = FeatureGraph(nodes: [loft, union])
        XCTAssertTrue(EditorViewModel.stepAbsorbedBodies(loft.id, affected: [made], in: document).contains(read))
    }

    // MARK: Revolve

    private func revolved() throws -> (EditorViewModel, FeatureID) {
        let vm = try makeViewModel()
        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let sketch = Sketch(name: "Side", plane: plane,
                            entities: [.rect(id: UUID(), min: SIMD2(2, 0), max: SIMD2(4, 4))])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        let node = FeatureNode(name: "Revolve", kind: .revolve(
            profile: ref(sketch, seed: SIMD2(3, 2)), plane: PlaneRef(source: .sketch(sketch.id)),
            axis: AxisRef(source: .explicit(RevolveAxis(point: .zero, direction: SIMD2(0, 1)))),
            angle: Expr(value: 90), boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
            elevation: nil), outputBodyIDs: [BodyID()])
        record(vm, node)
        return (vm, node.id)
    }

    private func angle(_ vm: EditorViewModel, _ id: FeatureID) -> Double? {
        guard case let .revolve(_, _, _, angle, _, _)? = kind(vm, id) else { return nil }
        return angle.value
    }

    func testARevolveRowOpensAndEditsTheSameStep() throws {
        let (vm, id) = try revolved()
        let count = nodes(vm), undo = vm.session.undoStack.undoCommands.count
        let body = try XCTUnwrap(vm.session.document.features.node(id)?.outputBodyIDs.first)
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.angle, 90)
        XCTAssertEqual(vm.toolContext?.elevation, 0)
        XCTAssertTrue(vm.showToolOptions)
        XCTAssertFalse(vm.sceneBodies.contains { $0.id == body }, "its own result is not drawn")
        vm.setRevolveAngle(180)
        vm.commitTool()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(nodes(vm), count)
        XCTAssertEqual(angle(vm, id), 180)
        XCTAssertEqual(vm.session.document.features.node(id)?.outputBodyIDs, [body])
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo + 1)
        guard case let .revolve(_, _, axis, _, _, elevation)? = kind(vm, id) else { return XCTFail() }
        XCTAssertEqual(axis.source, .explicit(RevolveAxis(point: .zero, direction: SIMD2(0, 1))))
        XCTAssertNil(elevation, "a flat revolve still records none")
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(angle(vm, id), 90)
    }

    func testARevolveCancelAndNoChange() throws {
        let (vm, id) = try revolved()
        let before = encoded(vm, id), undo = vm.session.undoStack.undoCommands.count
        vm.selectHistoryRow(id)
        vm.setRevolveAngle(45)
        vm.cancelToolFromPill()
        settle(vm)
        XCTAssertEqual(encoded(vm, id), before)
        vm.selectHistoryRow(id)
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(encoded(vm, id), before)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo)
    }

    func testTheRevolveAxisPickCancelReturnsToTheEdit() throws {
        let (vm, id) = try revolved()
        let count = nodes(vm)
        vm.selectHistoryRow(id)
        vm.reopenRevolveAxisPick()
        XCTAssertEqual(vm.mode, .pickingRevolveAxis)
        vm.cancelToolFromPill()
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, id)
        XCTAssertEqual(vm.toolContext?.angle, 90)
        vm.returnToProfileExtrude()
        XCTAssertEqual(vm.toolContext?.angle, 90, "the lit row does not make it an extrude")
        vm.setRevolveAngle(120)
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(nodes(vm), count)
        XCTAssertEqual(angle(vm, id), 120)
    }

    func testAnotherAxisKeepsTheStepsAngleAndElevation() throws {
        let (vm, id) = try revolved()
        vm.selectHistoryRow(id)
        vm.setRevolveElevation(3)
        vm.reopenRevolveAxisPick()
        let axis = RevolveAxis(point: SIMD2(5, 0), direction: SIMD2(0, 1))
        vm.applyRevolveAxis(axis, context: try XCTUnwrap(vm.toolContext))
        XCTAssertEqual(vm.toolContext?.angle, 90)
        XCTAssertEqual(vm.toolContext?.elevation, 3)
        vm.commitTool()
        settle(vm)
        guard case let .revolve(_, _, written, angle, _, elevation)? = kind(vm, id) else { return XCTFail() }
        XCTAssertEqual(written.source, .explicit(axis))
        XCTAssertEqual(angle, Expr(value: 90))
        XCTAssertEqual(elevation, Expr(value: 3))
    }

    func testDoneOnARevolveWaitsForTheKernel() throws {
        let (vm, id) = try revolved()
        let before = encoded(vm, id), undo = vm.session.undoStack.undoCommands.count
        vm.selectHistoryRow(id)
        waitUntil("opened") { vm.revolvePreviewJobs.isIdle }
        EditorViewModel.RevolvePreviewDebug.buildDelay = 0.3
        vm.setRevolveAngle(120)
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit)
        XCTAssertNotNil(vm.toolContext, "open until the kernel answers")
        XCTAssertFalse(vm.session.isRebuildPending, "nothing written")
        // The kernel refuses it.
        let input = try XCTUnwrap(vm.currentRevolveInput)
        let context = try XCTUnwrap(vm.toolContext)
        vm.finishRevolvePreviewJob(
            .init(id: try XCTUnwrap(vm.revolvePreviewJobs.running), request: .init(
                input: input, generation: vm.revolveGeneration, profile: context.profile,
                holes: context.holes, plane: context.plane)),
            built: (nil, "Refused.", true))
        XCTAssertEqual(vm.errorMessage, "Refused.")
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, id, "the tool stays open")
        XCTAssertEqual(encoded(vm, id), before)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo)

        // One that builds is written once it has.
        vm.setRevolveAngle(130)
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit)
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(angle(vm, id), 130)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo + 1)
    }

    func testTheAxisPickIgnoresTheStepsOwnHiddenResult() throws {
        let (vm, id) = try revolved()
        let count = nodes(vm)
        vm.selectHistoryRow(id)
        vm.reopenRevolveAxisPick()
        // The 90° end cap's outline, away from the sketch and above the
        // ground (its lowest edge lies on the Z axis, which can be hit): no
        // line but the old result's is under this ray.
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        let edge = try XCTUnwrap(RevolveAxisPicker.straightEdges(
            kernelSegments: body.render.kernelEdgeSegments, kernelIDs: body.render.kernelEdgeIDs,
            meshSegments: body.edges.segments, transform: body.transform.matrixFloat)
            .first { abs($0.0.z) > 1.5 && abs($0.1.z) > 1.5 && $0.0.y + $0.1.y > 1 }, "an edge off the sketch's plane")
        let middle = SIMD3<Float>((edge.0 + edge.1) / 2)
        let notice = vm.notice
        vm.pickRevolveAxis(ray: Ray(origin: middle + SIMD3(20, 13, 17),
                                    direction: simd_normalize(SIMD3(-20, -13, -17))))
        XCTAssertEqual(vm.mode, .pickingRevolveAxis, "nothing drawn there to pick")
        XCTAssertEqual(vm.notice, notice, "and nothing said about a line nobody sees")
        vm.cancelTool()
        XCTAssertEqual(nodes(vm), count)
    }

    // MARK: Sweep

    private func swept(helix: Bool = false, designed: Bool = true) throws -> (EditorViewModel, FeatureID) {
        let vm = try makeViewModel()
        let profile = Sketch(name: "Section", plane: .offsetGround(y: 0),
                             entities: [.rect(id: UUID(), min: SIMD2(-1, -1), max: SIMD2(1, 1))])
        let side = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let line = SketchEntity.line(id: UUID(), a: SIMD2(0, 0), b: SIMD2(0, 10))
        let path = Sketch(name: "Path", plane: side, entities: [line])
        vm.session.perform(AddSketchCommand(sketch: profile))
        vm.session.perform(AddSketchCommand(sketch: path))
        let design = SweepDesign(path: try XCTUnwrap(SweepPathBuilder.segments(of: line, exact: nil, in: side)))
        let spine = SweepPathBuilder.polyline(design.path).map { PointWrapper($0) }
        let node = FeatureNode(name: "Sweep", kind: .sweep(
            profile: ref(profile, seed: .zero), plane: PlaneRef(source: .sketch(profile.id)), spine: spine,
            boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
            helix: helix ? HelixSpec(axisPoint: .zero, axisDirection: SIMD3(0, 1, 0),
                                     referenceDirection: SIMD3(1, 0, 0), radius: 5, pitch: 4, turns: 2) : nil,
            design: designed ? design : nil), outputBodyIDs: [BodyID()])
        if helix || !designed {
            vm.session.recordAndRebuild([node], title: node.name) {}
            settle(vm)
        } else {
            record(vm, node)
        }
        return (vm, node.id)
    }

    private func twist(_ vm: EditorViewModel, _ id: FeatureID) -> Double? {
        guard case let .sweep(_, _, _, _, _, design?)? = kind(vm, id) else { return nil }
        return design.twist.value
    }

    func testASweepRowOpensAndEditsTheSameStep() throws {
        let (vm, id) = try swept()
        let count = nodes(vm), undo = vm.session.undoStack.undoCommands.count
        let body = try XCTUnwrap(vm.session.document.features.node(id)?.outputBodyIDs.first)
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.mode, .pickingSweepPath)
        XCTAssertTrue(vm.showToolOptions)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs.count, 1, "its path entity is found")
        XCTAssertFalse(vm.sceneBodies.contains { $0.id == body })
        vm.setSweepTwist(30)
        vm.commitTool()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(nodes(vm), count)
        XCTAssertEqual(twist(vm, id), 30)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo + 1)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(twist(vm, id), 0)
    }

    func testAHiddenPathSketchCanBePickedAgain() throws {
        let (vm, id) = try swept()
        let path = try XCTUnwrap(vm.session.document.sketches.first { $0.name == "Path" })
        // What Done does to the sketches a sweep used.
        vm.session.perform(SetItemVisibilityCommand(item: .sketch(path.id), isHidden: true))
        let ray = Ray(origin: SIMD3(0, 5, 20), direction: SIMD3(0, 0, -1))
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs.count, 1)
        vm.pickSweepPathEntity(ray: ray)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, [], "the tap took it out, and did not commit")
        vm.pickSweepPathEntity(ray: ray)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, path.entities.map(\.id), "picked again")
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, id)
        vm.cancelTool()
    }

    func testAPathLineDrawnTwiceIsPickedOnce() throws {
        let (vm, id) = try swept()
        let path = try XCTUnwrap(vm.session.document.sketches.first { $0.name == "Path" })
        var copy = Sketch(name: "Copy", plane: path.plane,
                          entities: [.line(id: UUID(), a: SIMD2(0, 10), b: SIMD2(0, 0))])
        copy.isHidden = true
        let on = SketchEntity.line(id: UUID(), a: SIMD2(0, 10), b: SIMD2(4, 16))
        vm.session.perform(AddSketchCommand(sketch: copy))
        vm.session.perform(AddSketchCommand(sketch: Sketch(name: "On", plane: path.plane, entities: [on])))
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, path.entities.map(\.id))
        vm.toggleSweepPathEntity(on.id)
        XCTAssertEqual(vm.toolContext?.sweepDesign?.path.count, 2, "on from the end, not back over itself")
        vm.cancelTool()

        // The visible one of the two, whichever was drawn first.
        vm.session.perform(SetItemVisibilityCommand(item: .sketch(path.id), isHidden: true))
        vm.session.perform(SetItemVisibilityCommand(item: .sketch(copy.id), isHidden: false))
        vm.selectHistoryRow(id)
        XCTAssertEqual(vm.toolContext?.sweepPathEntityIDs, copy.entities.map(\.id))
        vm.cancelTool()
    }

    func testDoneOnASweepWaitsForTheKernel() throws {
        let (vm, id) = try swept()
        vm.selectHistoryRow(id)
        waitUntil("opened") { vm.sweepPreviewJobs.isIdle }
        EditorViewModel.SweepPreviewDebug.buildDelay = 0.3
        vm.setSweepTwist(30)
        vm.commitTool()
        XCTAssertTrue(vm.isComputingSweepCommit)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, id, "open until the kernel answers")
        XCTAssertFalse(vm.session.isRebuildPending, "nothing written")
        XCTAssertEqual(twist(vm, id), 0)
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(twist(vm, id), 30)
    }

    func testASweepCancelFromThePathPickClosesUnchanged() throws {
        let (vm, id) = try swept()
        let before = encoded(vm, id), count = nodes(vm)
        vm.selectHistoryRow(id)
        vm.setSweepTwist(30)
        vm.cancelToolFromPill()
        XCTAssertNil(vm.toolContext, "never an extrude that could be added")
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(nodes(vm), count)
        XCTAssertEqual(encoded(vm, id), before)
        // No change: no undo step.
        let undo = vm.session.undoStack.undoCommands.count
        vm.selectHistoryRow(id)
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undo)
    }

    func testAHelixOrUndesignedSweepDoesNotOpen() throws {
        let (vm, id) = try swept(helix: true)
        XCTAssertFalse(EditorViewModel.reopensInTool(try XCTUnwrap(kind(vm, id))))
        XCTAssertFalse(vm.beginSweepEdit(id))
        let (old, oldID) = try swept(designed: false)
        XCTAssertFalse(EditorViewModel.reopensInTool(try XCTUnwrap(kind(old, oldID))))
        XCTAssertFalse(old.beginSweepEdit(oldID))
    }

    // MARK: Options window

    func testTheOptionsWindowStaysForABodyToolAHistoryRowOpened() throws {
        let f = try extruded()
        let vm = f.vm
        vm.selectHistoryRow(f.base)
        XCTAssertTrue(vm.bodyToolChangeKeepsOptions(), "a step edited in its tool")
        vm.cancelTool()
        vm.historyOpenedBodyTool = .shell
        XCTAssertFalse(vm.bodyToolChangeKeepsOptions(), "another tool is armed")
        XCTAssertNil(vm.historyOpenedBodyTool, "used once")
        XCTAssertFalse(vm.bodyToolChangeKeepsOptions(), "a switch by hand closes it")
    }
}
