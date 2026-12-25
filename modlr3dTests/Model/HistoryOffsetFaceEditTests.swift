//
//  HistoryOffsetFaceEditTests.swift
//  modlr3dTests
//
//  Offset Face and round-radius steps reopened in the Offset Face tool from
//  History: their faces picked on the body as it was before the step, the
//  arrow at the recorded value, and Done written into the same step as one
//  undo step, never a new one.
//

import SwiftData
import XCTest
import simd
import Euclid
@testable import modlr3d

@MainActor
final class HistoryOffsetFaceEditTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    override func setUpWithError() throws {
        try XCTSkipUnless(OCCTKernel.useOCCTAsSourceOfTruth, "offset face is B-rep only")
    }

    override func tearDown() {
        for vm in Self.retained { waitUntil("jobs finish") { vm.facePreviewJobs.isIdle } }
        super.tearDown()
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ done: @escaping () -> Bool) {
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
        let project = Project(name: "Offset Step Edit")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func settle(_ vm: EditorViewModel) {
        waitUntil("settled") {
            !vm.isComputingFaceCommit && !vm.session.isRebuildPending && vm.facePreviewJobs.isIdle
        }
    }

    private func record(_ vm: EditorViewModel, _ nodes: [FeatureNode]) {
        vm.session.recordAndRebuild(nodes, title: "Steps") {}
        settle(vm)
        XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "\(vm.session.lastEvalErrors)")
    }

    private func kind(_ vm: EditorViewModel, _ id: FeatureID) -> FeatureKind? {
        vm.session.document.features.node(id)?.kind
    }

    private func encoded(_ vm: EditorViewModel, _ id: FeatureID) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return vm.session.document.features.node(id).flatMap { try? encoder.encode($0) }
    }

    private func nodes(_ vm: EditorViewModel) -> Int { vm.session.document.features.nodes.count }
    private func undos(_ vm: EditorViewModel) -> Int { vm.session.undoStack.undoCommands.count }

    private func top(_ vm: EditorViewModel, _ body: BodyID) -> Double? {
        vm.session.document.body(with: body).map { EditorViewModel.worldBounds(of: $0).max.y }
    }

    /// The triangle of `body` whose outward normal is `normal` and whose
    /// centre is nearest `near` (body-local).
    private func seed(_ body: Body, normal: SIMD3<Double>, near: SIMD3<Double>) -> Int? {
        let mesh = body.render
        var best: (Int, Double)?
        for t in 0..<mesh.triangleCount {
            let p = (0..<3).map { SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + $0])]) }
            let n = simd_normalize(simd_cross(p[1] - p[0], p[2] - p[0]))
            guard simd_dot(n, normal) > 0.99 else { continue }
            let d = simd_distance((p[0] + p[1] + p[2]) / 3, near)
            if best == nil || d < best!.1 { best = (t, d) }
        }
        return best?.0
    }

    private func faceRef(_ body: Body, _ ref: BodyRef, normal: SIMD3<Double>, near: SIMD3<Double>) throws -> FaceRef {
        let t = try XCTUnwrap(seed(body, normal: normal, near: near))
        let target = try XCTUnwrap(OffsetFaceKit.target(in: body.render, seedTriangle: t))
        return FaceRef(body: ref, creator: ref.producer, role: .derived(index: 0),
                       signature: try XCTUnwrap(target.signature))
    }

    struct Offset {
        var vm: EditorViewModel
        var body: BodyID
        var ref: BodyRef
        var box: FeatureID
        var offset: FeatureID
        var top: Double
    }

    /// A 10 mm box (scaled by `scale` first) with its top offset `distance`.
    private func offset(_ distance: Expr = Expr(value: 2), scale: Double = 1) throws -> Offset {
        let vm = try makeViewModel()
        let body = BodyID()
        let box = FeatureNode(name: "Box", kind: .primitive(
            spec: .box(width: 10, depth: 10, height: 10), placement: .identity), outputBodyIDs: [body])
        let ref = BodyRef(producer: box.id, bodyID: body)
        record(vm, [box])
        if scale != 1 {
            var delta = Transform3D.identity
            delta.scale = scale
            record(vm, [FeatureNode(name: "Scale", kind: .transform(body: ref, delta: delta),
                                    outputBodyIDs: [BodyID()])])
        }
        let built = try XCTUnwrap(vm.session.document.body(with: body))
        let top = try XCTUnwrap(top(vm, body))
        let face = try faceRef(built, ref, normal: SIMD3(0, 1, 0), near: SIMD3(0, 5, 0))
        let node = FeatureNode(name: "Offset Face", kind: .offsetFace(body: ref, faces: [face], distance: distance),
                               outputBodyIDs: [body])
        record(vm, [node])
        return Offset(vm: vm, body: body, ref: ref, box: box.id, offset: node.id, top: top)
    }

    private func distance(_ vm: EditorViewModel) -> Double? {
        guard case let .extrude(d)? = vm.toolContext?.kind else { return nil }
        return d
    }

    // MARK: Open

    func testAnOffsetRowOpensTheToolOnTheStep() throws {
        let f = try offset()
        let vm = f.vm
        XCTAssertEqual(f.vm.session.document.body(with: f.body).map { EditorViewModel.worldBounds(of: $0).max.y },
                       f.top + 2)
        vm.selectHistoryRow(f.offset)
        XCTAssertEqual(vm.mode, .faceSelected(f.body))
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.offset)
        XCTAssertTrue(vm.toolContext?.isOffsetFace == true)
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        XCTAssertEqual(try XCTUnwrap(distance(vm)), 2, accuracy: 1e-9)
        XCTAssertEqual(vm.toolContext?.offsetDistanceType, .offset)
        XCTAssertTrue(vm.showToolOptions)
        XCTAssertTrue(vm.selection.isEmpty)
        XCTAssertEqual(vm.historySelection, f.offset)
        XCTAssertNil(vm.toolContext?.blendFeature)
        let edit = try XCTUnwrap(vm.toolContext?.stepEdit)
        let drawn = try XCTUnwrap(vm.sceneBodies.first { $0.id == f.body })
        XCTAssertEqual(drawn.meshRevision, edit.before.bodies[f.body]?.meshRevision, "drawn as before the step")
        settle(vm)
        vm.cancelToolFromPill()
    }

    // MARK: Done

    func testAnotherDistanceEditsTheSameStepInOneUndo() throws {
        let f = try offset()
        let vm = f.vm
        let count = nodes(vm), undo = undos(vm)
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(3)
        settle(vm)
        vm.commitTool()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(nodes(vm), count, "no step added")
        XCTAssertEqual(undos(vm), undo + 1)
        XCTAssertEqual(try XCTUnwrap(top(vm, f.body)), f.top + 3, accuracy: 1e-6)
        guard case let .offsetFace(_, _, d)? = kind(vm, f.offset) else { return XCTFail("offset kept") }
        XCTAssertEqual(d.value, 3, accuracy: 1e-9)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(try XCTUnwrap(top(vm, f.body)), f.top + 2, accuracy: 1e-6)
    }

    func testCancelAndNoChangeAddNoUndoStep() throws {
        let f = try offset()
        let vm = f.vm
        let before = encoded(vm, f.offset), undo = undos(vm)
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(4)
        settle(vm)
        vm.cancelToolFromPill()
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertEqual(encoded(vm, f.offset), before)
        vm.selectHistoryRow(f.offset)
        settle(vm)
        vm.commitTool()
        settle(vm)
        XCTAssertNil(vm.toolContext, "unchanged: closed")
        XCTAssertEqual(encoded(vm, f.offset), before)
        XCTAssertEqual(undos(vm), undo)
    }

    func testAZeroDistanceSaysSoAndStaysOpen() throws {
        let f = try offset()
        let vm = f.vm
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(0)
        vm.commitTool()
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        settle(vm)
        vm.cancelToolFromPill()
    }

    func testAVariableDrivenDistanceStaysDrivenWhenUntouched() throws {
        let f = try offset(Expr(value: 2, formula: "lift"))
        let vm = f.vm
        vm.selectHistoryRow(f.offset)
        let context = try XCTUnwrap(vm.toolContext)
        guard case let .offsetFace(_, faces, d)? = vm.offsetFaceStepKind(context, distance: 2) else {
            return XCTFail("an offset")
        }
        XCTAssertEqual(d.formula, "lift")
        guard case let .offsetFace(_, recorded, _)? = kind(vm, f.offset) else { return XCTFail("recorded") }
        XCTAssertEqual(faces, recorded, "an untouched face keeps its ref")
        settle(vm)
        vm.cancelToolFromPill()
    }

    func testAFaceTappedJoinsAndLeavesAndTheLastStays() throws {
        let f = try offset()
        let vm = f.vm
        let undo = undos(vm)
        vm.selectHistoryRow(f.offset)
        settle(vm)
        // The +X side, then the top again.
        let side = Ray(origin: SIMD3(40, 1, 1), direction: SIMD3(-1, 0, 0))
        vm.handle(.tap(ray: side))
        XCTAssertEqual(vm.toolContext?.offsetTargets.count, 2)
        XCTAssertTrue(vm.selection.isEmpty, "a tap never selects")
        vm.handle(.tap(ray: side))
        XCTAssertEqual(vm.toolContext?.offsetTargets.count, 1)
        vm.handle(.tap(ray: Ray(origin: SIMD3(1, 40, 1), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.toolContext?.offsetTargets.count, 1, "the last face stays")
        // Empty space does nothing.
        vm.handle(.tap(ray: Ray(origin: SIMD3(400, 400, 400), direction: SIMD3(0, 1, 0))))
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        vm.handle(.doubleTap(ray: Ray(origin: SIMD3(1, 40, 1), direction: SIMD3(0, -1, 0))))
        XCTAssertTrue(vm.isEditingOffsetFaceStep, "a double-tap on the body keeps the edit")
        vm.handle(.tap(ray: side))
        settle(vm)
        vm.commitTool()
        settle(vm)
        guard case let .offsetFace(_, faces, _)? = kind(vm, f.offset) else { return XCTFail("offset kept") }
        XCTAssertEqual(faces.count, 2)
        XCTAssertEqual(undos(vm), undo + 1)
        XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "\(vm.session.lastEvalErrors)")
    }

    func testTheRailNeverTurnsTheStepIntoAnotherTool() throws {
        let f = try offset()
        let vm = f.vm
        vm.selectHistoryRow(f.offset)
        vm.setFaceExtrudes(true)
        vm.editPickedFaceBlend()
        vm.beginMoveTool()
        vm.beginScaleTool()
        vm.beginRotateTool()
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        XCTAssertFalse(vm.faceTransformActive)
        XCTAssertEqual(vm.toolContext?.stepEdit?.featureID, f.offset)
        settle(vm)
        vm.cancelToolFromPill()
    }

    func testALongPressDoesNothingWhileTheStepIsOpen() throws {
        let f = try offset()
        let vm = f.vm
        let down = Ray(origin: SIMD3(1, 40, 1), direction: SIMD3(0, -1, 0))
        vm.presentSelectThrough(ray: down)
        XCTAssertNotNil(vm.selectThroughCandidates, "listed with nothing open")
        vm.selectThroughCandidates = nil
        vm.selectHistoryRow(f.offset)
        XCTAssertFalse(vm.canHoldSelect)
        vm.presentSelectThrough(ray: down)
        XCTAssertNil(vm.selectThroughCandidates)
        vm.beginHoldMarquee(at: .zero)
        XCTAssertNil(vm.marqueeState, "no selection box either")
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        settle(vm)
        vm.cancelToolFromPill()
        XCTAssertTrue(vm.canHoldSelect)
    }

    /// The step works on its face as it was before it: whatever starts next
    /// must not build on that.
    func testASketchStartedFromAnOpenStepIgnoresItsOldFace() throws {
        let f = try offset()
        let vm = f.vm
        let before = encoded(vm, f.offset), undo = undos(vm)
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(6)
        vm.startSketch(tool: .line)
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertNil(vm.openStepID)
        let sketch = try XCTUnwrap(vm.activeSketch)
        XCTAssertTrue(sketch.plane.isCoincident(with: vm.workPlane ?? vm.gridPosition.plane),
                      "where a sketch starts with nothing picked")
        XCTAssertEqual(encoded(vm, f.offset), before)
        XCTAssertLessThanOrEqual(undos(vm), undo + 1, "the sketch at most, never the step")
    }

    func testAPlaneStartedFromAnOpenStepAsksForItsFace() throws {
        let f = try offset()
        let vm = f.vm
        vm.selectHistoryRow(f.offset)
        vm.beginPlaneTool(.offset)
        settle(vm)
        XCTAssertNil(vm.toolContext)
        XCTAssertNil(vm.planeOffsetReference)
        XCTAssertTrue(vm.planePicks.isEmpty)
        XCTAssertEqual(vm.mode, .pickingPlaneReferences)
        vm.cancelPlaneTool()
        // A face picked as usual still seeds it, where the face is now.
        vm.handle(.tap(ray: Ray(origin: SIMD3(1, 40, 1), direction: SIMD3(0, -1, 0))))
        vm.beginPlaneTool(.offset)
        XCTAssertEqual(try XCTUnwrap(vm.planeOffsetReference).origin.y, f.top + 2, accuracy: 1e-6)
    }

    func testLoftIsNotOfferedOnAnOpenStep() throws {
        let f = try offset()
        let vm = f.vm
        vm.handle(.tap(ray: Ray(origin: SIMD3(1, 40, 1), direction: SIMD3(0, -1, 0))))
        XCTAssertTrue(vm.canStartLoftFromFace, "a face picked as usual")
        vm.selectHistoryRow(f.offset)
        XCTAssertFalse(vm.canStartLoftFromFace)
        settle(vm)
        vm.cancelToolFromPill()
    }

    func testToolsThatOnlyPickCloseAnOpenStep() throws {
        let f = try offset()
        let vm = f.vm
        let before = encoded(vm, f.offset), undo = undos(vm)
        for (name, start) in [("Axis", { vm.beginAxisTool() }), ("Section", { vm.beginSectionPlanePick() })]
            as [(String, () -> Void)] {
            vm.selectHistoryRow(f.offset)
            vm.setExtrudeDistance(6)
            start()
            settle(vm)
            XCTAssertNil(vm.toolContext, name)
            XCTAssertNil(vm.openStepID, name)
            XCTAssertNotEqual(vm.mode, .idle, "\(name) is armed")
            XCTAssertEqual(try XCTUnwrap(vm.sceneBodies.first { $0.id == f.body }).meshRevision,
                           vm.session.document.body(with: f.body)?.meshRevision, "\(name): the result shows again")
            vm.cancelTransientPicks()
            vm.mode = .idle
        }
        XCTAssertEqual(encoded(vm, f.offset), before)
        XCTAssertEqual(undos(vm), undo)
    }

    func testAnItemsRowTakesNoFaceFromAnOpenStepAtZero() throws {
        let f = try offset()
        let vm = f.vm
        var placement = Transform3D.identity
        placement.translation = SIMD3(60, 0, 0)
        let other = BodyID()
        record(vm, [FeatureNode(name: "Box", kind: .primitive(
            spec: .box(width: 4, depth: 4, height: 4), placement: placement), outputBodyIDs: [other])])
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(0)
        settle(vm)
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        vm.selectItemBody(other)
        XCTAssertNil(vm.toolContext, "the step closes")
        XCTAssertEqual(vm.selection, [other])
        XCTAssertTrue(vm.mixedPick.isEmpty, "its old face is not picked on the body as it is now")
    }

    func testAnImportClosesAnOpenStep() throws {
        let f = try offset()
        let vm = f.vm
        let before = encoded(vm, f.offset)
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(6)
        let line = "0\nSECTION\n2\nENTITIES\n0\nLINE\n8\n0\n10\n0\n20\n0\n11\n5\n21\n5\n0\nENDSEC\n0\nEOF\n"
        vm.importDXF(data: Data(line.utf8), fileName: "line.dxf")
        settle(vm)
        XCTAssertNil(vm.errorMessage)
        XCTAssertFalse(vm.session.document.sketches.isEmpty, "imported")
        XCTAssertNil(vm.toolContext)
        XCTAssertNil(vm.openStepID)
        XCTAssertEqual(encoded(vm, f.offset), before)
    }

    func testARefusedOffsetKeepsTheToolOpen() throws {
        let f = try offset()
        let vm = f.vm
        let undo = undos(vm)
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(-30)   // through the whole body
        settle(vm)
        vm.commitTool()
        settle(vm)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        XCTAssertEqual(undos(vm), undo)
        vm.cancelToolFromPill()
    }

    func testUndoSecondTapAndAnotherRow() throws {
        let f = try offset()
        let vm = f.vm
        let before = encoded(vm, f.offset)
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(5)
        vm.selectHistoryRow(f.offset)
        XCTAssertEqual(try XCTUnwrap(distance(vm)), 5, accuracy: 1e-9, "a second tap keeps it")
        vm.selectHistoryRow(f.box)
        XCTAssertNil(vm.toolContext?.stepEdit)
        XCTAssertEqual(encoded(vm, f.offset), before)
        vm.selectHistoryRow(f.offset)
        settle(vm)
        vm.undo()
        settle(vm)
        XCTAssertFalse(vm.isEditingOffsetFaceStep, "undo closes it")
    }

    func testASkippedStepOnlySelects() throws {
        let f = try offset()
        let vm = f.vm
        vm.setFeatureSuppressed(f.offset, true)
        settle(vm)
        vm.selectHistoryRow(f.offset)
        XCTAssertFalse(vm.isEditingOffsetFaceStep)
    }

    func testARolledBackStepOnlySelects() throws {
        let f = try offset()
        let vm = f.vm
        vm.rollbackToFeature(f.box)
        settle(vm)
        XCTAssertEqual(vm.session.document.features.rollbackIndex, 1, "the offset is rolled back")
        vm.selectHistoryRow(f.offset)
        XCTAssertFalse(vm.isEditingOffsetFaceStep)
        XCTAssertEqual(vm.historySelection, f.offset)
    }

    func testABodyMergedAwayLaterIsStillEditable() throws {
        let f = try offset()
        let vm = f.vm
        let other = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(30, 0, 0)
        let box = FeatureNode(name: "Box", kind: .primitive(
            spec: .box(width: 4, depth: 4, height: 4), placement: placement), outputBodyIDs: [other])
        let union = FeatureNode(name: "Union", kind: .boolean(
            kind: .union, target: BodyRef(producer: box.id, bodyID: other), tools: [f.ref]),
            outputBodyIDs: [other])
        record(vm, [box, union])
        XCTAssertNil(vm.session.document.body(with: f.body))
        vm.selectHistoryRow(f.offset)
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == f.body }, "shown as before the step")
        vm.setExtrudeDistance(1)
        settle(vm)
        vm.commitTool()
        settle(vm)
        guard case let .offsetFace(_, _, d)? = kind(vm, f.offset) else { return XCTFail("offset kept") }
        XCTAssertEqual(d.value, 1, accuracy: 1e-9)
        XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "the union still rebuilds")
    }

    func testAScaledBodyShowsAndWritesTheLocalDistance() throws {
        let f = try offset(scale: 2)
        let vm = f.vm
        let undo = undos(vm)
        vm.selectHistoryRow(f.offset)
        XCTAssertEqual(try XCTUnwrap(distance(vm)), 4, accuracy: 1e-9, "2 local is 4 on screen")
        settle(vm)
        vm.commitTool()
        settle(vm)
        XCTAssertEqual(undos(vm), undo, "untouched")
        vm.selectHistoryRow(f.offset)
        vm.setExtrudeDistance(6)
        settle(vm)
        vm.commitTool()
        settle(vm)
        guard case let .offsetFace(_, _, d)? = kind(vm, f.offset) else { return XCTFail("offset kept") }
        XCTAssertEqual(d.value, 3, accuracy: 1e-9)
    }

    // MARK: Round radius

    func testABlendRadiusStepOpensOnItsRadiusAndSwitchesKind() throws {
        let vm = try makeViewModel()
        let body = BodyID()
        let box = FeatureNode(name: "Box", kind: .primitive(
            spec: .box(width: 40, depth: 30, height: 20), placement: .identity), outputBodyIDs: [body])
        let ref = BodyRef(producer: box.id, bodyID: body)
        record(vm, [box])
        let plain = try XCTUnwrap(vm.session.document.body(with: body))
        let b = EditorViewModel.worldBounds(of: plain)
        let edges = EdgeTopology.selectableEdges(from: plain.render)
        let mid = SIMD3<Float>(Float((b.min.x + b.max.x) / 2), Float(b.max.y), Float(b.max.z))
        let edge = try XCTUnwrap(edges.min { simd_distance($0.midpoint, mid) < simd_distance($1.midpoint, mid) })
        let fillet = FeatureNode(name: "Fillet", kind: .fillet(
            body: ref, edges: [EdgeRef(body: ref, signature: EdgeTopology.signature(of: edge))],
            radius: Expr(value: 5)), outputBodyIDs: [body])
        record(vm, [fillet])
        let filleted = try XCTUnwrap(vm.session.document.body(with: body))
        let k = 5 - 5 / 2.0.squareRoot()
        let face = try faceRef(filleted, ref, normal: simd_normalize(SIMD3(0, 1, 1)),
                               near: SIMD3((b.min.x + b.max.x) / 2, b.max.y - k, b.max.z - k))
        let node = FeatureNode(name: "Offset Face", kind: .blendRadius(body: ref, faces: [face], radius: Expr(value: 8)),
                               outputBodyIDs: [body])
        record(vm, [node])
        vm.selectHistoryRow(node.id)
        XCTAssertTrue(vm.isEditingOffsetFaceStep)
        XCTAssertEqual(vm.toolContext?.offsetDistanceType, .radius)
        XCTAssertTrue(vm.toolContext?.reblendsFace == true)
        XCTAssertTrue(vm.setOffsetFaceDisplayValue(7))
        settle(vm)
        vm.commitTool()
        settle(vm)
        guard case let .blendRadius(_, _, r)? = kind(vm, node.id) else { return XCTFail("radius kept") }
        XCTAssertEqual(r.value, 7, accuracy: 1e-6)
        // Offset on the same round: the step becomes an offset.
        vm.selectHistoryRow(node.id)
        vm.setOffsetDistanceType(.offset)
        vm.setExtrudeDistance(-1)
        settle(vm)
        vm.commitTool()
        settle(vm)
        guard case let .offsetFace(sameBody, _, d)? = kind(vm, node.id) else { return XCTFail("now an offset") }
        XCTAssertEqual(sameBody, ref)
        XCTAssertEqual(d.value, -1, accuracy: 1e-9)
        XCTAssertEqual(vm.session.document.features.node(node.id)?.outputBodyIDs, [body])
    }
}
