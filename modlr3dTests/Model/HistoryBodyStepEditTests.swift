//
//  HistoryBodyStepEditTests.swift
//  modlr3dTests
//
//  Move / Rotate / Scale, Mirror and Pattern steps reopened in their tool
//  from History: opened with what they recorded, the step's result taken
//  away, and Apply written into the same step as one undo step, never a new
//  one.
//

import SwiftData
import XCTest
import simd
import Euclid
@testable import modlr3d

@MainActor
final class HistoryBodyStepEditTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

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
        let project = Project(name: "Body Step Edit")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func settle(_ vm: EditorViewModel) {
        waitUntil("rebuilt") { !vm.session.isRebuildPending }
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

    private func record(_ vm: EditorViewModel, _ nodes: [FeatureNode]) {
        vm.session.recordAndRebuild(nodes, title: "Steps") {}
        settle(vm)
        XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "\(vm.session.lastEvalErrors)")
    }

    private func centre(_ vm: EditorViewModel, _ body: BodyID) -> SIMD3<Double>? {
        guard let body = vm.session.document.body(with: body) else { return nil }
        let b = EditorViewModel.worldBounds(of: body)
        return SIMD3((b.min.x + b.max.x) / 2, (b.min.y + b.max.y) / 2, (b.min.z + b.max.z) / 2)
    }

    private func size(_ vm: EditorViewModel, _ body: BodyID) -> Double? {
        guard let body = vm.session.document.body(with: body) else { return nil }
        let b = EditorViewModel.worldBounds(of: body)
        return b.max.x - b.min.x
    }

    private func assertClose(_ a: SIMD3<Double>?, _ b: SIMD3<Double>, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        guard let a else { return XCTFail("missing \(message)", file: file, line: line) }
        XCTAssertLessThan(simd_distance(a, b), 1e-6, "\(a) vs \(b) \(message)", file: file, line: line)
    }

    private func box(_ x: Double, size: Double = 4) -> (node: FeatureNode, body: BodyID, ref: BodyRef) {
        var placement = Transform3D.identity
        placement.translation = SIMD3(x, 0, 0)
        let body = BodyID()
        let node = FeatureNode(name: "Box", kind: .primitive(
            spec: .box(width: size, depth: size, height: size), placement: placement), outputBodyIDs: [body])
        return (node, body, BodyRef(producer: node.id, bodyID: body))
    }

    private func shift(_ x: Double, _ y: Double = 0, _ z: Double = 0) -> Transform3D {
        var delta = Transform3D.identity
        delta.translation = SIMD3(x, y, z)
        return delta
    }

    // MARK: Fixtures

    struct Moved {
        var vm: EditorViewModel
        var body: BodyID
        var ref: BodyRef
        var move: FeatureID
        var start: SIMD3<Double>
    }

    /// A box moved 10 along X by a transform step.
    private func moved(_ delta: Transform3D? = nil) throws -> Moved {
        let vm = try makeViewModel()
        let b = box(0)
        record(vm, [b.node])
        let start = try XCTUnwrap(centre(vm, b.body))
        let move = FeatureNode(name: "Move", kind: .transform(body: b.ref, delta: delta ?? shift(10)),
                               outputBodyIDs: [BodyID()])
        record(vm, [move])
        return Moved(vm: vm, body: b.body, ref: b.ref, move: move.id, start: start)
    }

    private func delta(_ vm: EditorViewModel, _ id: FeatureID) -> Transform3D? {
        guard case let .transform(_, delta)? = kind(vm, id) else { return nil }
        return delta
    }

    // MARK: Move

    func testAMoveRowOpensTheGizmoOnTheStep() throws {
        let f = try moved()
        let vm = f.vm
        vm.selectHistoryRow(f.move)
        XCTAssertEqual(vm.mode, .editingMoveStep(f.move))
        XCTAssertEqual(vm.activeBodyTool, .move)
        XCTAssertTrue(vm.showToolOptions)
        XCTAssertEqual(vm.historySelection, f.move)
        XCTAssertTrue(vm.selection.isEmpty)
        assertClose(vm.moveStep?.displacement, SIMD3(10, 0, 0))
        let origin = try XCTUnwrap(vm.gizmoOrigin)
        assertClose(SIMD3(Double(origin.x), Double(origin.y), Double(origin.z)), f.start + SIMD3(10, 0, 0))
        let drawn = try XCTUnwrap(vm.sceneBodies.first { $0.id == f.body })
        XCTAssertEqual(drawn.transform, vm.moveStep?.placement)
        XCTAssertNil(vm.moveStep?.angleDegrees, "no Angle row for a plain move")
        XCTAssertFalse(vm.moveStepShowsFactor)
    }

    func testChangingTheMoveEditsTheSameStepInOneUndo() throws {
        let f = try moved()
        let vm = f.vm
        let count = nodes(vm), undo = undos(vm)
        vm.selectHistoryRow(f.move)
        vm.setMoveStepDisplacement(0, 20)
        vm.setMoveStepDisplacement(2, -3)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertNil(vm.bodyStepEdit)
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(nodes(vm), count, "no step added")
        XCTAssertEqual(undos(vm), undo + 1)
        assertClose(centre(vm, f.body), f.start + SIMD3(20, 0, -3))
        XCTAssertEqual(vm.historySelection, f.move)
        vm.session.undo()
        settle(vm)
        assertClose(centre(vm, f.body), f.start + SIMD3(10, 0, 0))
    }

    func testMoveCancelAndNoChangeAddNoUndoStep() throws {
        let f = try moved()
        let vm = f.vm
        let before = encoded(vm, f.move), undo = undos(vm)
        vm.selectHistoryRow(f.move)
        vm.setMoveStepDisplacement(1, 7)
        vm.cancelBodyTool()
        settle(vm)
        XCTAssertNil(vm.bodyStepEdit)
        XCTAssertEqual(encoded(vm, f.move), before)
        XCTAssertEqual(undos(vm), undo)
        vm.selectHistoryRow(f.move)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(encoded(vm, f.move), before)
        XCTAssertEqual(undos(vm), undo)
    }

    func testADragAwayAndBackCountsAsNoChange() throws {
        let f = try moved()
        let vm = f.vm
        let before = encoded(vm, f.move), undo = undos(vm)
        vm.selectHistoryRow(f.move)
        vm.setMoveStepDisplacement(0, 10.3)
        vm.setMoveStepDisplacement(0, 10)
        vm.beginMove()
        vm.applyRotation(part: .yRing, degrees: 40)
        vm.applyRotation(part: .yRing, degrees: 0)
        vm.endMove()
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(encoded(vm, f.move), before)
        XCTAssertEqual(undos(vm), undo)
    }

    func testASecondTapKeepsUnappliedChangesAndAnotherRowLeavesItUnchanged() throws {
        let f = try moved()
        let vm = f.vm
        let second = FeatureNode(name: "Move", kind: .transform(body: f.ref, delta: shift(0, 5)),
                                 outputBodyIDs: [BodyID()])
        record(vm, [second])
        let before = encoded(vm, f.move)
        vm.selectHistoryRow(f.move)
        vm.setMoveStepDisplacement(0, 30)
        vm.selectHistoryRow(f.move)
        assertClose(vm.moveStep?.displacement, SIMD3(30, 0, 0), "kept")
        vm.selectHistoryRow(second.id)
        XCTAssertEqual(vm.mode, .editingMoveStep(second.id))
        assertClose(vm.moveStep?.displacement, SIMD3(0, 5, 0))
        vm.cancelBodyTool()
        XCTAssertEqual(encoded(vm, f.move), before)
    }

    func testUndoWhileMovingClosesTheEdit() throws {
        let f = try moved()
        let vm = f.vm
        vm.selectHistoryRow(f.move)
        vm.setMoveStepDisplacement(0, 30)
        vm.undo()
        settle(vm)
        XCTAssertNil(vm.bodyStepEdit)
        XCTAssertNotEqual(vm.mode, .editingMoveStep(f.move))
    }

    func testASkippedOrRolledBackMoveOnlySelects() throws {
        let f = try moved()
        let vm = f.vm
        vm.setFeatureSuppressed(f.move, true)
        settle(vm)
        vm.selectHistoryRow(f.move)
        XCTAssertNil(vm.bodyStepEdit)
        vm.setFeatureSuppressed(f.move, false)
        settle(vm)
        let first = try XCTUnwrap(vm.session.document.features.nodes.first?.id)
        vm.rollbackToFeature(first)
        settle(vm)
        XCTAssertEqual(vm.session.document.features.rollbackIndex, 1, "the move is rolled back")
        vm.selectHistoryRow(f.move)
        XCTAssertNil(vm.bodyStepEdit)
    }

    func testAMovedBodyMergedAwayLaterIsShownAndEditable() throws {
        let f = try moved()
        let vm = f.vm
        let other = box(30)
        let union = FeatureNode(name: "Union", kind: .boolean(kind: .union, target: other.ref, tools: [f.ref]),
                                outputBodyIDs: [other.body])
        record(vm, [other.node, union])
        XCTAssertNil(vm.session.document.body(with: f.body), "merged away")
        vm.selectHistoryRow(f.move)
        XCTAssertEqual(vm.mode, .editingMoveStep(f.move))
        XCTAssertTrue(vm.scene.bodies.contains { $0.id == f.body }, "drawn again while edited")
        vm.setMoveStepDisplacement(0, 28)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "the union built on it still rebuilds")
        XCTAssertEqual(vm.session.document.body(with: other.body).map { _ in true }, true)
    }

    func testADragAndATypedArrowDistanceMoveOnlyThePendingDelta() throws {
        let f = try moved()
        let vm = f.vm
        let undo = undos(vm), bodies = vm.session.document.bodies.count
        vm.selectHistoryRow(f.move)
        vm.copyOnDrag = true   // left on: never copies here
        vm.beginMove()
        vm.updateMove(delta: SIMD3(0, 5, 0))
        vm.endMove()
        assertClose(vm.moveStep?.displacement, SIMD3(10, 5, 0))
        vm.beginAxisDistanceEntry(.zAxis)
        vm.commitAxisMove(distance: 2)
        assertClose(vm.moveStep?.displacement, SIMD3(10, 5, 2))
        XCTAssertEqual(undos(vm), undo, "nothing applied yet")
        XCTAssertEqual(vm.session.document.bodies.count, bodies, "nothing copied")
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(undos(vm), undo + 1)
        XCTAssertEqual(vm.session.document.bodies.count, bodies)
        assertClose(centre(vm, f.body), f.start + SIMD3(10, 5, 2))
    }

    func testARingTurnsAboutTheGizmoAndShowsTheAngle() throws {
        let f = try moved()
        let vm = f.vm
        vm.selectHistoryRow(f.move)
        let pivot = try XCTUnwrap(vm.gizmoOrigin)
        vm.beginMove()
        vm.applyRotation(part: .yRing, degrees: 90)
        vm.endMove()
        XCTAssertEqual(abs(try XCTUnwrap(vm.moveStep?.angleDegrees)), 90, accuracy: 1e-9)
        // About the gizmo: the box centre stays put.
        assertClose(vm.moveStep?.displacement, SIMD3(10, 0, 0))
        let origin = try XCTUnwrap(vm.gizmoOrigin)
        XCTAssertLessThan(simd_distance(origin, pivot), 1e-4)
        vm.applyBodyTool()
        settle(vm)
        let delta = try XCTUnwrap(delta(vm, f.move))
        XCTAssertEqual(abs(simd_normalize(delta.rotation).angle), .pi / 2, accuracy: 1e-9)
    }

    func testTheAngleTurnsAboutTheStepsOwnAxis() throws {
        // 30° about the vertical line through (5, 0, 7).
        let line = SIMD3<Double>(5, 0, 7)
        let recorded = MoveStepPlacement.turn(simd_quatd(angle: .pi / 6, axis: SIMD3(0, 1, 0)), about: line)
        let f = try moved(recorded)
        let vm = f.vm
        vm.selectHistoryRow(f.move)
        XCTAssertEqual(try XCTUnwrap(vm.moveStep?.angleDegrees), 30, accuracy: 1e-9)
        vm.setMoveStepAngle(0)
        vm.setMoveStepAngle(45)
        vm.applyBodyTool()
        settle(vm)
        let expected = MoveStepPlacement.turn(simd_quatd(angle: .pi / 4, axis: SIMD3(0, 1, 0)), about: line)
        XCTAssertTrue(MoveStepPlacement.same(try XCTUnwrap(delta(vm, f.move)), expected))
    }

    func testAScaleStepEditsItsFactorAboutTheCentre() throws {
        var scaled = shift(10)
        scaled.scale = 2
        let f = try moved(scaled)
        let vm = f.vm
        let size = try XCTUnwrap(size(vm, f.body))
        let where_ = try XCTUnwrap(centre(vm, f.body))
        vm.selectHistoryRow(f.move)
        XCTAssertTrue(vm.moveStepShowsFactor)
        vm.setMoveStepFactor(3)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(try XCTUnwrap(self.size(vm, f.body)), size * 1.5, accuracy: 1e-6)
        assertClose(centre(vm, f.body), where_, "the centre stays")
        XCTAssertEqual(delta(vm, f.move)?.scale ?? 0, 3, accuracy: 1e-12)
    }

    func testTheMoveStepMathAsPlainValues() {
        let base = Transform3D.identity
        var move = MoveStepPlacement(base: base, centre: SIMD3(1, 2, 3), delta: shift(4))
        XCTAssertNil(move.axis)
        move.setDisplacement(SIMD3(4, 1, 0))
        XCTAssertEqual(move.delta.translation, SIMD3(4, 1, 0))
        // A turn about a line off the origin is found again from the delta.
        let q = simd_quatd(angle: 2.0, axis: simd_normalize(SIMD3(1, 1, 0)))
        let pivot = SIMD3<Double>(3, -2, 5)
        let line = MoveStepPlacement.rotationLine(of: MoveStepPlacement.turn(q, about: pivot))
        let found = try? XCTUnwrap(line)
        if let found {
            let offset = found.point - pivot
            let across = offset - simd_dot(offset, found.direction) * found.direction
            XCTAssertLessThan(simd_length(across), 1e-9, "the same line")
        }
        // 0 then 45 keeps the line.
        move.rotate(simd_quatd(angle: .pi / 3, axis: SIMD3(0, 0, 1)), about: SIMD3(9, 9, 0))
        move.setAngle(degrees: 0)
        XCTAssertEqual(move.angleDegrees ?? .nan, 0, accuracy: 1e-9)
        let kept = move.axis
        move.setAngle(degrees: 45)
        XCTAssertEqual(move.angleDegrees ?? .nan, 45, accuracy: 1e-9)
        XCTAssertEqual(move.axis, kept, "typed angles keep the line")
        XCTAssertEqual(kept?.point, SIMD3(9, 9, 0), "the point the ring turned about")
        // Scaled about where the centre lands.
        let fixed = move.delta.applying(to: move.centre)
        move.setFactor(2)
        XCTAssertLessThan(simd_distance(move.delta.applying(to: move.centre), fixed), 1e-9)
        XCTAssertTrue(MoveStepPlacement.same(move.delta, move.delta))
    }

    /// The ring turns about the gizmo, which sits at the body's centre: a
    /// typed angle must too, whatever the step moved or scaled already.
    func testATypedAngleAfterARingDragLeavesTheCentreWhereItIs() {
        var scaled = shift(-10)
        scaled.scale = 2
        for recorded in [shift(100), scaled] {
            var move = MoveStepPlacement(base: .identity, centre: SIMD3(10, 0, 0), delta: recorded)
            let centre = move.delta.applying(to: move.centre)
            move.rotate(simd_quatd(angle: .pi / 18, axis: SIMD3(0, 0, 1)), about: centre)
            for degrees in [20.0, 0, 135] {
                move.setAngle(degrees: degrees)
                XCTAssertEqual(move.angleDegrees ?? .nan, degrees, accuracy: 1e-9)
                assertClose(move.delta.applying(to: move.centre), centre, "typed \(degrees)")
            }
            move.setAngle(degrees: 0)
            XCTAssertTrue(MoveStepPlacement.same(move.delta, recorded), "0 is the step as recorded")
            // Moved on, the line goes along.
            move.translate(by: SIMD3(0, 7, 0))
            move.setAngle(degrees: 60)
            assertClose(move.delta.applying(to: move.centre), centre + SIMD3(0, 7, 0), "after a move")
        }
    }

    func testATypedAngleAfterARingDragKeepsTheRecordedMove() throws {
        let f = try moved(shift(100))
        let vm = f.vm
        vm.selectHistoryRow(f.move)
        vm.beginMove()
        vm.applyRotation(part: .yRing, degrees: 10)
        vm.endMove()
        vm.setMoveStepAngle(20)
        vm.applyBodyTool()
        settle(vm)
        assertClose(centre(vm, f.body), f.start + SIMD3(100, 0, 0))
    }

    // MARK: Mirror

    struct Mirrored {
        var vm: EditorViewModel
        var body: BodyID
        var copy: BodyID
        var mirror: FeatureID
    }

    /// A box at x = 10 mirrored across the YZ plane.
    private func mirrored(keep: Bool = true) throws -> Mirrored {
        let vm = try makeViewModel()
        let b = box(10)
        record(vm, [b.node])
        let copy = BodyID()
        let mirror = FeatureNode(name: "Mirror", kind: .mirror(
            body: b.ref, plane: PlaneRef(source: .explicit(.worldYZ)), keepOriginal: keep), outputBodyIDs: [copy])
        record(vm, [mirror])
        return Mirrored(vm: vm, body: b.body, copy: copy, mirror: mirror.id)
    }

    func testAMirrorRowOpensWithItsPlaneAndPreview() throws {
        let f = try mirrored()
        let vm = f.vm
        vm.selectHistoryRow(f.mirror)
        XCTAssertEqual(vm.mode, .editingMirrorStep(f.mirror))
        XCTAssertEqual(vm.activeBodyTool, .mirror)
        XCTAssertTrue(vm.showToolOptions)
        XCTAssertTrue(vm.mirrorStep?.keepOriginal == true)
        XCTAssertEqual(vm.mirrorStepPlaneLabel, "YZ Plane")
        let scene = vm.scene
        XCTAssertFalse(scene.bodies.contains { $0.id == f.copy }, "its own result is taken away")
        XCTAssertTrue(scene.bodies.contains { $0.id == vm.mirrorStepPreviewID })
        XCTAssertFalse(scene.planePickers.isEmpty)
    }

    func testAnotherPlaneEditsTheSameStep() throws {
        let f = try mirrored()
        let vm = f.vm
        let count = nodes(vm), undo = undos(vm)
        vm.selectHistoryRow(f.mirror)
        var plane = SketchPlane.worldYZ
        plane.origin = SIMD3(20, 0, 0)
        vm.setMirrorStepPlane(plane)
        XCTAssertEqual(vm.mirrorStepPlaneLabel, "Picked Plane")
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(nodes(vm), count)
        XCTAssertEqual(undos(vm), undo + 1)
        XCTAssertEqual(try XCTUnwrap(centre(vm, f.copy)).x, 30, accuracy: 1e-6)
        guard case let .mirror(_, ref, _)? = kind(vm, f.mirror), case .explicit = ref.source else {
            return XCTFail("an explicit plane")
        }
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(try XCTUnwrap(centre(vm, f.copy)).x, -10, accuracy: 1e-6)
    }

    func testAnUntouchedPlaneKeepsItsRefAndKeepOriginalsToggles() throws {
        let vm = try makeViewModel()
        let b = box(10)
        let sketch = Sketch(name: "Plane", plane: .worldYZ, entities: [])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        record(vm, [b.node])
        let copy = BodyID()
        let mirror = FeatureNode(name: "Mirror", kind: .mirror(
            body: b.ref, plane: PlaneRef(source: .sketch(sketch.id)), keepOriginal: true), outputBodyIDs: [copy])
        record(vm, [mirror])
        vm.selectHistoryRow(mirror.id)
        // Picked again: the same plane, so still untouched.
        vm.setMirrorStepPlane(.worldYZ)
        vm.setMirrorStepKeepsOriginal(false)
        vm.applyBodyTool()
        settle(vm)
        guard case let .mirror(_, ref, keep)? = kind(vm, mirror.id) else { return XCTFail("mirror kept") }
        XCTAssertEqual(ref, PlaneRef(source: .sketch(sketch.id)))
        XCTAssertFalse(keep)
        XCTAssertNil(vm.session.document.body(with: b.body), "moved to the other side")
        XCTAssertNotNil(vm.session.document.body(with: copy))
    }

    func testAFaceTapSetsThePlaneAndAMissChangesNothing() throws {
        let f = try mirrored()
        let vm = f.vm
        vm.selectHistoryRow(f.mirror)
        let before = try XCTUnwrap(vm.mirrorStep?.plane)
        vm.handle(.tap(ray: Ray(origin: SIMD3(500, 500, 500), direction: SIMD3(0, 1, 0))))
        XCTAssertEqual(vm.mirrorStep?.plane, before)
        let top = try XCTUnwrap(vm.session.document.body(with: f.body).map(EditorViewModel.worldBounds(of:)))
        vm.handle(.tap(ray: Ray(origin: SIMD3(10, 50, 0.3), direction: SIMD3(0, -1, 0))))
        let plane = try XCTUnwrap(vm.mirrorStep?.plane)
        XCTAssertEqual(abs(simd_normalize(plane.normal).y), 1, accuracy: 1e-9)
        XCTAssertEqual(plane.origin.y, top.max.y, accuracy: 1e-6)
        XCTAssertEqual(vm.mode, .editingMirrorStep(f.mirror), "still open")
        XCTAssertTrue(vm.selection.isEmpty)
    }

    func testMirrorCancelAndUndoLeaveTheStep() throws {
        let f = try mirrored()
        let vm = f.vm
        let before = encoded(vm, f.mirror), undo = undos(vm)
        vm.selectHistoryRow(f.mirror)
        vm.setMirrorStepKeepsOriginal(false)
        vm.cancelBodyTool()
        XCTAssertEqual(encoded(vm, f.mirror), before)
        XCTAssertEqual(undos(vm), undo)
        vm.selectHistoryRow(f.mirror)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(undos(vm), undo, "no change, no undo step")
        vm.selectHistoryRow(f.mirror)
        vm.undo()
        settle(vm)
        XCTAssertNil(vm.bodyStepEdit)
    }

    func testTheMirrorPreviewIsTheReflectedMesh() throws {
        let f = try mirrored()
        let source = try XCTUnwrap(f.vm.session.document.body(with: f.body))
        let preview = EditorViewModel.mirroredPreview(of: source, across: .worldYZ)
        XCTAssertEqual(preview.mesh.positions.count, source.render.positions.count)
        let xs = preview.mesh.positions.map(\.x)
        XCTAssertLessThan(try XCTUnwrap(xs.max()), 0, "on the other side")
        XCTAssertEqual(preview.mesh.indices[1], source.render.indices[2], "winding flipped")
    }

    // MARK: Pattern

    struct Patterned {
        var vm: EditorViewModel
        var body: BodyID
        var pattern: FeatureID
        var spec: PatternSpec
    }

    private func patterned(_ spec: PatternSpec) throws -> Patterned {
        let vm = try makeViewModel()
        let b = box(0, size: 2)
        record(vm, [b.node])
        let pattern = FeatureNode(name: "Pattern", kind: .pattern(body: b.ref, spec: spec),
                                  outputBodyIDs: (1..<spec.count).map { _ in BodyID() })
        record(vm, [pattern])
        return Patterned(vm: vm, body: b.body, pattern: pattern.id, spec: spec)
    }

    private func spec(_ vm: EditorViewModel, _ id: FeatureID) -> PatternSpec? {
        guard case let .pattern(_, spec, _, _)? = kind(vm, id) else { return nil }
        return spec
    }

    func testAPatternRowOpensTheBarWithItsValues() throws {
        let f = try patterned(PatternSpec(kind: .linear, axis: SIMD3(0, 0, 1), count: 3, spacing: 5))
        let vm = f.vm
        let copies = try XCTUnwrap(vm.session.document.features.node(f.pattern)?.outputBodyIDs)
        vm.selectHistoryRow(f.pattern)
        XCTAssertEqual(vm.mode, .patterning)
        XCTAssertEqual(vm.activeBodyTool, .pattern)
        XCTAssertTrue(vm.showToolOptions)
        // A linear step opens in Pattern – Linear, in the Z slot.
        let z = try XCTUnwrap(vm.linearPattern?.directions[2])
        XCTAssertEqual(z.count, 3)
        XCTAssertEqual(z.distance, 5)
        XCTAssertEqual(z.axis, SIMD3(0, 0, 1))
        XCTAssertEqual(vm.linearPattern?.directions[0].count, 1)
        XCTAssertTrue(vm.sceneBodies.allSatisfy { !copies.contains($0.id) }, "its copies are taken away")
        XCTAssertEqual(vm.scene.bodies.filter { $0.id == f.body }.count, 1, "the original, once")
        XCTAssertEqual(vm.scene.bodies.filter { !$0.isPickable }.count, 2, "and two copies")
    }

    func testASubtractPatternStepFollowsItsQuantityInOneUndo() throws {
        let vm = try makeViewModel()
        func node(_ x: Double, _ y: Double, _ size: SIMD3<Double>) -> (node: FeatureNode, ref: BodyRef) {
            var placement = Transform3D.identity
            placement.translation = SIMD3(x, y, 0)
            let body = BodyID()
            let node = FeatureNode(name: "Box", kind: .primitive(
                spec: .box(width: size.x, depth: size.z, height: size.y), placement: placement), outputBodyIDs: [body])
            return (node, BodyRef(producer: node.id, bodyID: body))
        }
        let plate = node(0, 0, SIMD3(100, 10, 40)), peg = node(-30, -10, SIMD3(4, 40, 4))
        record(vm, [plate.node, peg.node])
        let result = BooleanIntent(op: .subtract, resolvedTargets: [plate.ref])
        let pattern = FeatureNode(name: "Pattern", kind: .pattern(
            body: peg.ref, spec: PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0), count: 3, spacing: 20), result: result),
            outputBodyIDs: [plate.ref.bodyID])
        record(vm, [pattern])
        func volume() -> Double? { vm.session.document.body(with: plate.ref.bodyID).map { MeasureKit.volume(of: $0) } }
        XCTAssertEqual(try XCTUnwrap(volume()), 40_000 - 3 * 160, accuracy: 1)
        XCTAssertNil(vm.session.document.body(with: peg.ref.bodyID))
        let count = nodes(vm), undo = undos(vm)

        vm.selectHistoryRow(pattern.id)
        XCTAssertEqual(vm.linearPattern?.op, .subtract)
        XCTAssertEqual(vm.linearPattern?.targets, [plate.ref.bodyID])
        let shown = try XCTUnwrap(vm.sceneBodies.first { $0.id == plate.ref.bodyID })
        XCTAssertEqual(MeasureKit.volume(of: shown), 40_000, accuracy: 1, "the target as it was before the step")
        waitUntil("the recorded result, without touching anything") { vm.currentLinearResult?.bodies != nil }
        vm.setLinearPatternCount(0, 4)
        XCTAssertNil(vm.currentLinearResult, "the old result is not for these values")
        waitUntil("result") { vm.currentLinearResult != nil }
        XCTAssertNotNil(vm.currentLinearResult?.bodies, "\(String(describing: vm.currentLinearResult?.failure))")
        vm.applyBodyTool()
        settle(vm)
        XCTAssertNil(vm.patternState)
        XCTAssertEqual(nodes(vm), count, "never a new pattern")
        XCTAssertEqual(undos(vm), undo + 1)
        XCTAssertEqual(try XCTUnwrap(volume()), 40_000 - 4 * 160, accuracy: 1)
        guard case let .pattern(_, _, _, kept)? = kind(vm, pattern.id) else { return XCTFail("pattern") }
        XCTAssertEqual(kept, result)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(try XCTUnwrap(volume()), 40_000 - 3 * 160, accuracy: 1)
    }

    /// A plate and a peg through it, and the Linear tool open on the peg.
    private func pegOnPlate() throws -> (vm: EditorViewModel, plate: BodyID, peg: BodyID) {
        let vm = try makeViewModel()
        func box(_ x: Double, _ y: Double, _ size: SIMD3<Double>) -> FeatureNode {
            var placement = Transform3D.identity
            placement.translation = SIMD3(x, y, 0)
            return FeatureNode(name: "Box", kind: .primitive(
                spec: .box(width: size.x, depth: size.z, height: size.y), placement: placement),
                               outputBodyIDs: [BodyID()])
        }
        let plate = box(0, 0, SIMD3(100, 10, 40)), peg = box(-30, -10, SIMD3(4, 40, 4))
        record(vm, [plate, peg])
        vm.selection = [peg.outputBodyIDs[0]]
        vm.beginLinearPattern()
        vm.setLinearPatternDistance(0, 20)
        return (vm, plate.outputBodyIDs[0], peg.outputBodyIDs[0])
    }

    func testANewSubtractPatternTakesTheTouchedBodyAndIsOneUndo() throws {
        let (vm, plate, peg) = try pegOnPlate()
        let count = nodes(vm), undo = undos(vm)
        vm.setLinearPatternResult(.subtract)
        XCTAssertEqual(vm.linearPattern?.targets, [plate])
        XCTAssertTrue(vm.canApplyBodyTool, "Apply can wait for the build")
        // Pressed before the result lands: it waits, then commits.
        vm.applyBodyTool()
        XCTAssertTrue(vm.isComputingCommit)
        waitUntil("commit") { vm.patternState == nil }
        XCTAssertFalse(vm.isComputingCommit)
        XCTAssertEqual(nodes(vm), count + 1)
        XCTAssertEqual(undos(vm), undo + 1)
        XCTAssertNil(vm.session.document.body(with: peg))
        XCTAssertEqual(MeasureKit.volume(of: try XCTUnwrap(vm.session.document.body(with: plate))),
                       40_000 - 3 * 160, accuracy: 1)
        XCTAssertEqual(vm.selection, [plate])
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(nodes(vm), count)
        XCTAssertNotNil(vm.session.document.body(with: peg))
        XCTAssertEqual(MeasureKit.volume(of: try XCTUnwrap(vm.session.document.body(with: plate))), 40_000, accuracy: 1)
    }

    func testAUnionThatDoesNotTouchIsRefusedAndTheToolStays() throws {
        let (vm, plate, _) = try pegOnPlate()
        vm.setLinearPatternResult(.union)
        vm.removeLinearPatternTarget(plate)
        let undo = undos(vm)
        waitUntil("refusal") { vm.currentLinearResult != nil }
        XCTAssertNotNil(vm.linearPatternResultStatus)
        XCTAssertFalse(vm.canApplyBodyTool)
        vm.applyBodyTool()
        XCTAssertNotNil(vm.linearPattern)
        XCTAssertEqual(undos(vm), undo)
        // Back to separate bodies: allowed again, nothing left running.
        vm.setLinearPatternResult(.newBody)
        XCTAssertTrue(vm.canApplyBodyTool)
        XCTAssertNil(vm.linearResultToken)
        vm.cancelBodyTool()
        XCTAssertNil(vm.linearResult)
    }

    /// Three pegs 60 apart, two through the plate: the third is a body of its
    /// own, all in one undo step that replays to the same bodies.
    func testAUnionThatLeavesSeveralBodiesIsOneUndoAndReplays() throws {
        let (vm, plate, peg) = try pegOnPlate()
        let undo = undos(vm)
        vm.setLinearPatternDistance(0, 60)
        vm.setLinearPatternResult(.union)
        waitUntil("result") { vm.currentLinearResult?.bodies != nil }
        XCTAssertEqual(vm.linearPatternResultStatus, LinearPatternText.status(.ready(bodies: 2)))
        vm.applyBodyTool()
        XCTAssertEqual(undos(vm), undo + 1)
        let made = Set(vm.session.document.bodies.map(\.id))
        XCTAssertEqual(made.count, 2)
        XCTAssertTrue(made.contains(plate)); XCTAssertFalse(made.contains(peg))
        XCTAssertEqual(Set(vm.session.document.bodies.map(\.name)).count, 2)
        let alone = try XCTUnwrap(made.subtracting([plate]).first)
        XCTAssertEqual(MeasureKit.volume(of: try XCTUnwrap(vm.session.document.body(with: alone))), 640, accuracy: 1)

        // Reopened and shortened: the lone peg goes, and comes back as itself.
        let step = try XCTUnwrap(vm.session.document.features.nodes.last)
        vm.selectHistoryRow(step.id)
        vm.setLinearPatternCount(0, 2)
        waitUntil("two") { vm.currentLinearResult?.bodies != nil }
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(vm.session.document.bodies.map(\.id), [plate])
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(Set(vm.session.document.bodies.map(\.id)), made)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(Set(vm.session.document.bodies.map(\.id)), [plate, peg])
    }

    /// The plate and peg joined by a Union that never reaches the box `far`.
    private func unionPastAFarBox() throws -> (vm: EditorViewModel, plate: BodyID, peg: BodyID, far: BodyID, step: FeatureNode) {
        let vm = try makeViewModel()
        func box(_ x: Double, _ size: SIMD3<Double>) -> FeatureNode {
            var placement = Transform3D.identity
            placement.translation = SIMD3(x, 0, 0)
            return FeatureNode(name: "Box", kind: .primitive(
                spec: .box(width: size.x, depth: size.z, height: size.y), placement: placement), outputBodyIDs: [BodyID()])
        }
        // At the origin, so it is still a primitive that can be resized.
        let far = box(0, SIMD3(5, 5, 5))
        let plate = box(200, SIMD3(100, 10, 40)), peg = box(170, SIMD3(4, 40, 4))
        record(vm, [far, plate, peg])
        let ids = [far, plate, peg].map { $0.outputBodyIDs[0] }
        vm.selection = [ids[2]]
        vm.beginLinearPattern()
        vm.setLinearPatternDistance(0, 20)
        vm.setLinearPatternResult(.union)
        for id in ids.prefix(2) where vm.linearPattern?.targets.contains(id) == false { vm.linearPattern?.targets.append(id) }
        XCTAssertEqual(vm.linearPattern.map { Set($0.targets) }, Set(ids.prefix(2)))
        waitUntil("result") { vm.currentLinearResult?.bodies != nil }
        vm.applyBodyTool()
        return (vm, ids[1], ids[2], ids[0], try XCTUnwrap(vm.session.document.features.nodes.last))
    }

    /// The step owns what it joined, not the body it left alone nor the ones it
    /// used up: fresh from Apply, edited since, and in a design just opened,
    /// before anything has replayed it.
    func testAUnionOwnsOnlyTheBodiesItMade() throws {
        for (edited, reopened) in [(false, false), (true, false), (false, true), (true, true)] {
            let f = try unionPastAFarBox()
            var vm = f.vm
            let message = "edited \(edited), reopened \(reopened)"
            if edited {
                guard case let .pattern(_, spec, _, _) = f.step.kind else { return XCTFail("pattern") }
                var wider = spec
                wider.directions = wider.directions?.map {
                    var direction = $0
                    if direction.count > 1 { direction.distance = 25 }
                    return direction
                }
                vm.session.editPatternFeature(f.step.id, spec: wider)
                settle(vm)
                XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, message)
            }
            if reopened {
                vm.session.save()
                vm = EditorViewModel(project: vm.session.project, modelContext: vm.session.modelContext)
                Self.retained.append(vm)
                XCTAssertTrue(vm.session.evalCache.entries.isEmpty, "nothing replayed yet")
            }
            let document = { vm.session.document }
            XCTAssertEqual(document().features.node(f.step.id)?.outputBodyIDs.contains(f.plate), true, message)
            let farName = document().body(with: f.far)?.name, pegName = document().removedBodyNames[f.peg]
            XCTAssertNotNil(farName); XCTAssertNotNil(pegName, message)
            XCTAssertEqual(vm.featureNode(owning: f.plate)?.id, f.step.id, message)
            XCTAssertEqual(vm.featureNode(owning: f.far)?.name, "Box", message)
            vm.selectFeature(f.step.id)
            XCTAssertEqual(vm.selection, [f.plate], message)
            vm.renameFeature(f.step.id, to: "Ribs")
            XCTAssertEqual(document().body(with: f.plate)?.name, "Ribs", message)
            XCTAssertEqual(document().body(with: f.far)?.name, farName, message)
            XCTAssertEqual(document().removedBodyNames[f.peg], pegName, message)

            // Resizing the box it left alone edits the box's own step.
            let count = nodes(vm)
            vm.commitPrimitiveSpec(.box(width: 9, depth: 5, height: 5), for: f.far)
            XCTAssertEqual(nodes(vm), count, message)
            XCTAssertEqual(document().body(with: f.far)?.primitive, .box(width: 9, depth: 5, height: 5), message)

            // Skipped, it made nothing.
            vm.setFeatureSuppressed(f.step.id, true)
            settle(vm)
            XCTAssertEqual(vm.featureNode(owning: f.plate)?.name, "Box", message)
            XCTAssertEqual(vm.featureNode(owning: f.peg)?.name, "Box", message)
        }
    }

    /// An earlier edit that makes a Union reach another body is written down
    /// with it, and undone with it.
    func testAnEarlierEditChangesWhatAUnionOwns() throws {
        let f = try unionPastAFarBox()
        let vm = f.vm
        func outputs() -> [BodyID]? { vm.session.document.features.node(f.step.id)?.outputBodyIDs }
        let applied = try XCTUnwrap(outputs())
        XCTAssertEqual(applied.filter { [f.far, f.plate, f.peg].contains($0) }, [f.plate])
        let undo = undos(vm)
        let box = try XCTUnwrap(vm.session.document.features.nodes.first { $0.outputBodyIDs == [f.far] })
        var beside = Transform3D.identity
        beside.translation = SIMD3(140, 0, 0)
        vm.session.editFeature(box.id, to: .primitive(spec: .box(width: 60, depth: 5, height: 5), placement: beside))
        settle(vm)
        XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "\(vm.session.lastEvalErrors)")
        XCTAssertEqual(vm.session.document.bodies.count, 1)
        XCTAssertEqual(outputs()?.filter { [f.far, f.plate, f.peg].contains($0) },
                       vm.session.document.bodies.map(\.id), "the one body left, whichever id it wears")
        XCTAssertEqual(undos(vm), undo + 1)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(outputs(), applied)
        XCTAssertEqual(vm.featureNode(owning: f.far)?.id, box.id)
    }

    func testAUnionIsNotCountedWhileAnArrowIsDragged() throws {
        let (vm, _, _) = try pegOnPlate()
        vm.setLinearPatternResult(.union)
        XCTAssertEqual(vm.linearPatternStatus?.text, "Computing…")
        waitUntil("result") { vm.currentLinearResult?.bodies != nil }
        let landed = vm.linearPatternStatus
        XCTAssertEqual(landed, LinearPatternText.status(.ready(bodies: 1)))
        XCTAssertTrue(vm.beginLinearPatternDrag(0, ray: Ray(origin: SIMD3(0, 0, 300), direction: SIMD3(0, 0, -1)), unit: 1))
        XCTAssertNil(vm.linearResultToken)
        XCTAssertNil(vm.linearPatternStatus, "nothing is computing, and the count is not known")
        vm.endLinearPatternDrag()
        waitUntil("again") { vm.currentLinearResult?.bodies != nil }
        XCTAssertEqual(vm.linearPatternStatus, landed)
        vm.cancelBodyTool()
    }

    /// The assistant's pattern: a replay can't bring an import back, so it is
    /// refused before anything is recorded.
    func testTheAssistantCannotUseUpAnImportedBody() async throws {
        let vm = try makeViewModel()
        let made = box(0, size: 10)
        await vm.session.recordAndRebuild([made.node], title: "Box").landed()
        var loose = try XCTUnwrap(vm.session.document.body(with: made.body))
        loose = Body(id: BodyID(), name: "Imported", transform: loose.transform, primitive: nil,
                     render: loose.render, revision: 99)
        vm.session.perform(AddBodyCommand(body: loose, title: "Import"))
        AgentBridge.shared.register(vm, documentName: "Imported")
        defer { AgentBridge.shared.unregister(vm) }
        let spec = PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0), count: 2, spacing: 5)
        let count = nodes(vm), undo = undos(vm)
        for op in [AgentExecOp.pattern(body: loose.id, spec: spec, boolean: .union),
                   .pattern(body: made.body, spec: spec, boolean: .subtract, targets: [loose.id])] {
            let response = await AgentBridge.shared.handle(.exec(op))
            XCTAssertEqual(response.status, 409)
            XCTAssertTrue(String(decoding: response.body, as: UTF8.self).contains("body_without_history"))
            XCTAssertNotNil(vm.session.document.body(with: loose.id))
            XCTAssertEqual(nodes(vm), count); XCTAssertEqual(undos(vm), undo)
        }
        let response = await AgentBridge.shared.handle(
            .exec(.pattern(body: made.body, spec: spec, boolean: .union)))
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(nodes(vm), count + 1)
        XCTAssertEqual(MeasureKit.volume(of: try XCTUnwrap(vm.session.document.body(with: made.body))), 1500, accuracy: 1)
        // Past a box it doesn't reach: the reply's step does not claim that box.
        let far = box(80)
        await vm.session.recordAndRebuild([far.node], title: "Box").landed()
        let past = await AgentBridge.shared.handle(
            .exec(.pattern(body: made.body, spec: spec, boolean: .union, targets: [far.body])))
        XCTAssertEqual(past.status, 200)
        let step = try XCTUnwrap(vm.session.document.features.nodes.last)
        XCTAssertEqual(step.outputBodyIDs.first, made.body)
        XCTAssertFalse(step.outputBodyIDs.contains(far.body))
    }

    /// The original keeps its look whatever the result, and a tap can make it
    /// what the copies cut.
    func testTheOriginalStaysSolidAndCanBeCutByItsCopies() throws {
        let vm = try makeViewModel()
        let block = box(0, size: 10)
        record(vm, [block.node])
        let id = block.ref.bodyID
        vm.selection = [id]
        vm.beginLinearPattern()
        vm.setLinearPatternDistance(0, 6)
        func original() -> [BodyDrawable] { vm.scene.bodies.filter { $0.id == id } }
        func isSolid(_ message: String) {
            XCTAssertEqual(original().count, 1, message)
            XCTAssertEqual(original().first?.isTranslucent, false, message)
            XCTAssertEqual(original().first?.selectionState, SelectionStateSelected.rawValue, message)
        }
        isSolid("New Body")
        vm.setLinearPatternResult(.union)
        waitUntil("union") { vm.currentLinearResult?.bodies != nil }
        isSolid("Union")
        vm.setLinearPatternResult(.intersect)
        isSolid("Intersect, nothing picked")
        vm.linearPattern?.tap(id)
        XCTAssertEqual(vm.linearPattern?.targets, [id])
        isSolid("Intersect, building")
        waitUntil("intersect") { vm.currentLinearResult?.bodies != nil }
        isSolid("what the original shares with the copies")
        vm.setLinearPatternResult(.subtract)
        waitUntil("subtract") { vm.currentLinearResult?.bodies != nil }
        isSolid("the original, cut")
        vm.applyBodyTool()
        XCTAssertEqual(vm.session.document.bodies.map(\.id), [id])
        XCTAssertEqual(MeasureKit.volume(of: try XCTUnwrap(vm.session.document.body(with: id))), 6 * 100, accuracy: 1)
        let step = try XCTUnwrap(vm.session.document.features.nodes.last)
        vm.selectHistoryRow(step.id)
        XCTAssertEqual(vm.linearPattern?.sources, [id]); XCTAssertEqual(vm.linearPattern?.targets, [id])
        waitUntil("reopened") { vm.currentLinearResult?.bodies != nil }
        vm.setLinearPatternDistance(0, 8)
        waitUntil("wider") { vm.currentLinearResult?.bodies != nil }
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(MeasureKit.volume(of: try XCTUnwrap(vm.session.document.body(with: id))), 8 * 100, accuracy: 1)
    }

    /// A Union's result wears its first body's id, which later steps read.
    func testTakingTheFirstBodyOutAndBackKeepsAUnionsResult() throws {
        let vm = try makeViewModel()
        let a = box(0, size: 10), b = box(10, size: 10)
        record(vm, [a.node, b.node])
        let first = a.ref.bodyID, second = b.ref.bodyID
        let pattern = FeatureNode(name: "Pattern", kind: .pattern(
            body: a.ref, spec: PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0), count: 2, spacing: 20),
            extraBodies: [b.ref], result: BooleanIntent(op: .union, resolvedTargets: [])), outputBodyIDs: [first])
        record(vm, [pattern])
        XCTAssertNotNil(vm.session.document.body(with: first))
        let undo = undos(vm)

        vm.selectHistoryRow(pattern.id)
        vm.linearPattern?.toggleSource(first)
        vm.linearPattern?.toggleSource(first)
        XCTAssertEqual(vm.linearPattern?.sources, [second, first])
        waitUntil("result") { vm.currentLinearResult?.bodies != nil }
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(undos(vm), undo, "the same bodies: nothing changed")

        vm.selectHistoryRow(pattern.id)
        vm.linearPattern?.toggleSource(first)
        vm.linearPattern?.toggleSource(first)
        vm.setLinearPatternCount(0, 3)
        waitUntil("result") { vm.currentLinearResult?.bodies != nil }
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(vm.session.document.features.node(pattern.id)?.outputBodyIDs.first, first)
        XCTAssertNotNil(vm.session.document.body(with: first))
        XCTAssertNil(vm.session.document.body(with: second))
    }

    func testGrowingAndShrinkingTheCountEditsTheSameStep() throws {
        let f = try patterned(PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0), count: 3, spacing: 5))
        let vm = f.vm
        let count = nodes(vm), undo = undos(vm)
        vm.selectHistoryRow(f.pattern)
        vm.setLinearPatternCount(0, 5)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertNil(vm.bodyStepEdit)
        XCTAssertNil(vm.patternState)
        XCTAssertEqual(nodes(vm), count, "never a new pattern")
        XCTAssertEqual(undos(vm), undo + 1)
        XCTAssertEqual(vm.session.document.features.node(f.pattern)?.outputBodyIDs.count, 4)
        XCTAssertEqual(vm.session.document.bodies.count, 5)
        vm.selectHistoryRow(f.pattern)
        vm.setLinearPatternCount(0, 2)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(vm.session.document.bodies.count, 2)
        vm.session.undo()
        settle(vm)
        XCTAssertEqual(vm.session.document.bodies.count, 5)
    }

    func testAnOddAxisRotateInstancesAndTheAngleAreKeptExactly() throws {
        let recorded = PatternSpec(kind: .circular, axis: SIMD3(0, 1, 0), center: SIMD3(10, 0, 0), count: 3,
                                   totalAngle: 1.234567, rotateInstances: false)
        let f = try patterned(recorded)
        let vm = f.vm
        vm.selectHistoryRow(f.pattern)
        XCTAssertEqual(vm.circularPattern?.axis, SIMD3(0, 1, 0))
        XCTAssertEqual(vm.circularPattern?.center, SIMD3(10, 0, 0))
        XCTAssertEqual(vm.circularPattern?.rotateInstances, false)
        vm.setCircularPatternCount(4)
        vm.applyBodyTool()
        settle(vm)
        var expected = recorded
        expected.count = 4
        XCTAssertEqual(spec(vm, f.pattern), expected, "axis, centre, angle and rotation exactly as recorded")
    }

    /// Boxes 40 apart along X, all in one pattern step.
    private func patternedBodies(_ n: Int, _ spec: PatternSpec) throws
        -> (vm: EditorViewModel, bodies: [BodyID], pattern: FeatureID) {
        let vm = try makeViewModel()
        let boxes = (0..<n).map { box(Double($0) * 40, size: 2) }
        record(vm, boxes.map(\.node))
        let extras = boxes.dropFirst().map(\.ref)
        let pattern = FeatureNode(
            name: "Pattern", kind: .pattern(body: boxes[0].ref, spec: spec, extraBodies: extras.isEmpty ? nil : extras),
            outputBodyIDs: (0..<n * (spec.count - 1)).map { _ in BodyID() })
        record(vm, [pattern])
        return (vm, boxes.map(\.body), pattern.id)
    }

    func testACircularStepOfSeveralBodiesPreviewsThemAll() throws {
        let f = try patternedBodies(2, PatternSpec(kind: .circular, axis: SIMD3(0, 1, 0), count: 3))
        f.vm.selectHistoryRow(f.pattern)
        XCTAssertEqual(f.vm.mode, .patterning)
        XCTAssertTrue(f.vm.isCircularPatternOpen)
        XCTAssertEqual(f.vm.circularPattern?.sources, f.bodies)
        // 2 original bodies + 4 non-pickable preview copies (2 per source)
        XCTAssertEqual(f.vm.scene.bodies.count, 6, "two bodies and four preview copies")
        XCTAssertEqual(f.vm.scene.bodies.filter { !$0.isPickable }.count, 4)
        f.vm.cancelBodyTool()
        XCTAssertEqual(f.vm.scene.bodies.filter { $0.id == f.bodies[1] }.count, 1)
    }

    func testAPatternStepsCountStopsAtTheLimitForItsBodies() throws {
        let f = try patternedBodies(3, PatternSpec(kind: .circular, axis: SIMD3(0, 1, 0), count: 2))
        XCTAssertEqual(f.vm.patternMaxCount(f.pattern), 333)
        // The row's field and stepper stop there too.
        let row = try XCTUnwrap(f.vm.historyRows.first { $0.id == f.pattern })
        XCTAssertEqual(row.patternMaxCount, 333)
        XCTAssertEqual(row.acceptedPatternCount(5000), 333)
        XCTAssertEqual(row.acceptedPatternCount(4), 4)
        XCTAssertEqual(row.acceptedPatternCount(0), 1)
        let one = try patterned(PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0), count: 2, spacing: 5))
        XCTAssertEqual(one.vm.patternMaxCount(one.pattern), PatternKit.maxPatternResult)
        f.vm.editPatternCount(f.pattern, 5000)
        settle(f.vm)
        XCTAssertEqual(spec(f.vm, f.pattern)?.count, 333)
        XCTAssertEqual(f.vm.session.document.bodies.count, 999)
        f.vm.selectHistoryRow(f.pattern)
        XCTAssertEqual(f.vm.openPatternStepMaxCount, 333)
        f.vm.patternState?.count = 900
        f.vm.applyBodyTool()
        settle(f.vm)
        XCTAssertEqual(spec(f.vm, f.pattern)?.count, 333)
    }

    func testRePickingAPatternsBodyKeepsItsCopiesIDs() throws {
        for recorded in [PatternSpec(kind: .linear, axis: SIMD3(0, 0, 1), count: 3, spacing: 9),
                         PatternSpec(kind: .circular, axis: SIMD3(0, 1, 0), center: SIMD3(0, 0, 50), count: 3)] {
            let vm = try makeViewModel()
            let a = box(0, size: 2), b = box(40, size: 2)
            record(vm, [a.node, b.node])
            let copies = [BodyID(), BodyID()]
            let pattern = FeatureNode(name: "Pattern", kind: .pattern(body: a.ref, spec: recorded), outputBodyIDs: copies)
            record(vm, [pattern])
            let move = FeatureNode(name: "Move", kind: .transform(
                body: BodyRef(producer: pattern.id, bodyID: copies[1]), delta: shift(0, 7)), outputBodyIDs: [copies[1]])
            record(vm, [move])

            XCTAssertTrue(vm.beginReferenceEdit(pattern.id))
            vm.handle(.tap(ray: Ray(origin: SIMD3(40, 30, 0), direction: SIMD3(0, -1, 0))))
            settle(vm)
            guard case let .pattern(body, _, _, _)? = kind(vm, pattern.id) else { return XCTFail("pattern kept") }
            XCTAssertEqual(body.bodyID, b.body)
            XCTAssertEqual(vm.session.document.features.node(pattern.id)?.outputBodyIDs, copies)
            XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "the later Move still finds its copy")
        }
    }

    func testRePickingABodyThatIsAlreadyInThePatternKeepsItsOwnCopies() throws {
        let f = try patternedBodies(2, PatternSpec(kind: .linear, axis: SIMD3(0, 0, 1), count: 3, spacing: 9))
        let before = try XCTUnwrap(f.vm.session.document.features.node(f.pattern)?.outputBodyIDs)
        XCTAssertTrue(f.vm.beginReferenceEdit(f.pattern))
        f.vm.handle(.tap(ray: Ray(origin: SIMD3(40, 30, 0), direction: SIMD3(0, -1, 0))))
        settle(f.vm)
        XCTAssertEqual(f.vm.session.document.features.node(f.pattern)?.outputBodyIDs, Array(before.suffix(2)))
    }

    func testADoubleTapKeepsLinearPatternOpenWithItsValues() throws {
        let vm = try makeViewModel()
        let b = box(0, size: 2)
        record(vm, [b.node])
        vm.selection = [b.body]
        XCTAssertTrue(vm.prefersImmediatePointerClick)
        vm.beginPattern(.linear)
        XCTAssertFalse(vm.prefersImmediatePointerClick, "a double-click must not send its first click alone")
        vm.setLinearPatternDistance(0, 17)
        let opened = vm.linearPattern
        for input in [TapInputKind.finger, .pencil, .pointer] {
            for x: Float in [0, 17, 300] { // the body, a copy, empty space
                vm.tapInput = input
                vm.handle(.doubleTap(ray: Ray(origin: SIMD3(x, 30, 0), direction: SIMD3(0, -1, 0))))
                XCTAssertEqual(vm.mode, .patterning, "\(input) at \(x)")
                XCTAssertEqual(vm.linearPattern, opened)
            }
        }
    }

    func testPreviewCopiesAreNotCutByASection() throws {
        let vm = try makeViewModel()
        let b = box(0, size: 2)
        record(vm, [b.node])
        vm.sectionState = EditorViewModel.SectionState(basePlane: .worldXY)
        let caps = vm.scene.profileFills.count
        XCTAssertGreaterThan(caps, 0, "the section cuts the body")
        XCTAssertTrue(vm.sectionInterferingBodyIDs.isEmpty)
        vm.selection = [b.body]
        vm.beginPattern(.linear)
        vm.setLinearPatternDistance(0, 1) // copies overlap the body
        XCTAssertEqual(vm.scene.bodies.filter { !$0.isPickable }.count, 2)
        XCTAssertTrue(vm.sectionInterferingBodyIDs.isEmpty)
        XCTAssertEqual(vm.scene.profileFills.count, caps)
    }

    func testAPatternCancelOrNoChangeAndAFreshPatternLater() throws {
        let f = try patterned(PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0), count: 3, spacing: 5))
        let vm = f.vm
        let before = encoded(vm, f.pattern), undo = undos(vm)
        vm.selectHistoryRow(f.pattern)
        vm.setLinearPatternDistance(0, 9)
        vm.cancelBodyTool()
        XCTAssertNil(vm.patternState)
        XCTAssertNil(vm.bodyStepEdit)
        vm.selectHistoryRow(f.pattern)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(encoded(vm, f.pattern), before)
        XCTAssertEqual(undos(vm), undo)
        // A refused Apply (too few) keeps the step open and adds nothing.
        vm.selectHistoryRow(f.pattern)
        vm.setLinearPatternCount(0, 1)
        XCTAssertFalse(vm.canApplyBodyTool, "every quantity 1: Apply is off")
        vm.applyBodyTool()
        XCTAssertNotNil(vm.bodyStepEdit)
        vm.undo()
        settle(vm)
        XCTAssertNil(vm.bodyStepEdit, "undo closes it")
        XCTAssertNil(vm.patternState, "a later Pattern starts fresh")
    }

    func testTheRecordedAxisMatchesAWorldOrConstructionAxis() throws {
        let vm = try makeViewModel()
        XCTAssertEqual(vm.patternAxisChoice(for: PatternSpec(kind: .circular, axis: SIMD3(0, 0, 1))), .world(.z))
        XCTAssertEqual(vm.patternAxisChoice(for: PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0),
                                                             center: SIMD3(5, 5, 5))), .world(.x),
                       "a linear pattern has no centre to match")
        XCTAssertEqual(vm.patternAxisChoice(for: PatternSpec(kind: .circular, axis: SIMD3(0, 0, 1),
                                                             center: SIMD3(1, 0, 0))), .recorded)
        XCTAssertEqual(vm.patternAxisChoice(for: PatternSpec(kind: .circular, axis: SIMD3(0, 0, -1))), .recorded)
    }

    // MARK: Mirror and Pattern rows

    /// Rows of both kinds on one box: a second tap keeps what is not applied,
    /// another row closes it unchanged.
    func testASecondTapKeepsAMirrorOrPatternAndAnotherRowClosesItUnchanged() throws {
        let f = try mirrored()
        let vm = f.vm
        let ref = try XCTUnwrap(vm.session.document.features.nodes.first).id
        let pattern = FeatureNode(name: "Pattern", kind: .pattern(
            body: BodyRef(producer: ref, bodyID: f.body),
            spec: PatternSpec(kind: .linear, axis: SIMD3(0, 0, 1), count: 2, spacing: 8)), outputBodyIDs: [BodyID()])
        record(vm, [pattern])
        let mirrorBefore = encoded(vm, f.mirror), patternBefore = encoded(vm, pattern.id), undo = undos(vm)

        vm.selectHistoryRow(f.mirror)
        vm.setMirrorStepKeepsOriginal(false)
        vm.selectHistoryRow(f.mirror)
        XCTAssertEqual(vm.mirrorStep?.keepOriginal, false, "kept")
        vm.selectHistoryRow(pattern.id)
        XCTAssertEqual(vm.mode, .patterning)
        XCTAssertNil(vm.mirrorStep)
        vm.setLinearPatternCount(2, 6)
        vm.selectHistoryRow(pattern.id)
        XCTAssertEqual(vm.linearPattern?.directions[2].count, 6, "kept")
        vm.selectHistoryRow(f.mirror)
        XCTAssertEqual(vm.mode, .editingMirrorStep(f.mirror))
        XCTAssertNil(vm.patternState)
        XCTAssertEqual(vm.mirrorStep?.keepOriginal, true, "opened as recorded")
        vm.cancelBodyTool()
        settle(vm)
        XCTAssertEqual(encoded(vm, f.mirror), mirrorBefore)
        XCTAssertEqual(encoded(vm, pattern.id), patternBefore)
        XCTAssertEqual(undos(vm), undo)
    }

    func testASkippedOrRolledBackMirrorOrPatternOnlySelects() throws {
        let m = try mirrored()
        m.vm.setFeatureSuppressed(m.mirror, true)
        settle(m.vm)
        m.vm.selectHistoryRow(m.mirror)
        XCTAssertNil(m.vm.bodyStepEdit)
        let p = try patterned(PatternSpec(kind: .linear, axis: SIMD3(1, 0, 0), count: 3, spacing: 5))
        p.vm.rollbackToFeature(try XCTUnwrap(p.vm.session.document.features.nodes.first).id)
        settle(p.vm)
        p.vm.selectHistoryRow(p.pattern)
        XCTAssertNil(p.vm.bodyStepEdit)
        XCTAssertNil(p.vm.patternState)
        XCTAssertEqual(p.vm.historySelection, p.pattern)
    }

    /// The body it copies was joined to another afterwards: it shows again
    /// while the step is open, and the later step still builds.
    func testAPatternOrMirrorOfABodyMergedAwayLaterIsShownAndEditable() throws {
        for mirrors in [true, false] {
            let vm = try makeViewModel()
            let a = box(10), other = box(12)
            record(vm, [a.node, other.node])
            let copy = BodyID()
            let step = FeatureNode(name: "Step", kind: mirrors
                ? .mirror(body: a.ref, plane: PlaneRef(source: .explicit(.worldYZ)), keepOriginal: true)
                : .pattern(body: a.ref, spec: PatternSpec(kind: .linear, axis: SIMD3(0, 0, 1), count: 2, spacing: 20)),
                                   outputBodyIDs: [copy])
            record(vm, [step])
            record(vm, [FeatureNode(name: "Union", kind: .boolean(kind: .union, target: other.ref, tools: [a.ref]),
                                    outputBodyIDs: [other.body])])
            XCTAssertNil(vm.session.document.body(with: a.body), "used up")
            vm.selectHistoryRow(step.id)
            XCTAssertNotNil(vm.bodyStepEdit)
            XCTAssertTrue(vm.sceneBodies.contains { $0.id == a.body }, "shown as before the step")
            if mirrors {
                var plane = SketchPlane.worldYZ
                plane.origin = SIMD3(-5, 0, 0)
                vm.setMirrorStepPlane(plane)
            } else {
                vm.setLinearPatternDistance(2, 30)
            }
            vm.applyBodyTool()
            settle(vm)
            XCTAssertTrue(vm.session.lastEvalErrors.isEmpty, "\(vm.session.lastEvalErrors)")
            let at = try XCTUnwrap(centre(vm, copy))
            XCTAssertEqual(mirrors ? at.x : at.z, mirrors ? -20 : 30, accuracy: 1e-6)
            XCTAssertNil(vm.session.document.body(with: a.body), "still joined")
        }
    }

    func testAPlaneTileTapSetsTheMirrorPlane() throws {
        let f = try mirrored()
        let vm = f.vm
        vm.selectHistoryRow(f.mirror)
        let tile = try XCTUnwrap(vm.worldPlaneTiles.first { abs(simd_normalize($0.plane.normal).z) > 0.999 })
        let at = tile.plane.toWorld((tile.localMin + tile.localMax) / 2)
        let n = simd_normalize(tile.plane.normal)
        let from = at + n * 40
        vm.handle(.tap(ray: Ray(origin: SIMD3(Float(from.x), Float(from.y), Float(from.z)),
                                direction: SIMD3(Float(-n.x), Float(-n.y), Float(-n.z)))))
        let plane = try XCTUnwrap(vm.mirrorStep?.plane)
        XCTAssertTrue(EditorViewModel.samePlane(plane, tile.plane))
        XCTAssertEqual(vm.mode, .editingMirrorStep(f.mirror))
    }

    // MARK: - Translate

    private func translatedStep(copy: Bool = false) throws -> (vm: EditorViewModel, body: BodyID, ref: BodyRef, step: FeatureID, start: SIMD3<Double>) {
        let vm = try makeViewModel()
        let b = box(0)
        record(vm, [b.node])
        let start = try XCTUnwrap(centre(vm, b.body))
        let step = FeatureNode(
            name: copy ? "Translate Copy" : "Translate",
            kind: .translate(design: TranslateDesign(
                bodies: [b.ref], start: .zero, end: SIMD3(10, 0, 0), copy: copy)),
            outputBodyIDs: [BodyID()])
        record(vm, [step])
        return (vm, b.body, b.ref, step.id, start)
    }

    func testATranslateRowOpensWithRecordedValuesAndPreviewsFromBefore() throws {
        let f = try translatedStep(copy: false)
        let vm = f.vm
        vm.selectHistoryRow(f.step)
        XCTAssertEqual(vm.mode, .translating)
        XCTAssertTrue(vm.showToolOptions)
        XCTAssertTrue(vm.selection.isEmpty)
        XCTAssertEqual(vm.translateTool?.bodies, [f.body])
        XCTAssertEqual(vm.translateTool?.start, .zero)
        XCTAssertEqual(vm.translateTool?.end, SIMD3(10, 0, 0))
        XCTAssertEqual(vm.translateTool?.copy, false)
        XCTAssertNil(vm.translateTool?.active)
        XCTAssertEqual(vm.bodyStepEdit?.edit.featureID, f.step)
        assertClose(vm.translateBody(f.body)?.transform.translation, .zero, "previews from before the step")
    }

    func testTranslateUnchangedApplyWritesNothing() throws {
        let f = try translatedStep(copy: false)
        let vm = f.vm
        let before = encoded(vm, f.step)
        let undo = undos(vm)
        vm.selectHistoryRow(f.step)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertNotEqual(vm.mode, .translating)
        XCTAssertEqual(encoded(vm, f.step), before)
        XCTAssertEqual(undos(vm), undo)
    }

    func testTranslateMoveToCopyAndBack() throws {
        let f = try translatedStep(copy: false)
        let vm = f.vm
        let undo = undos(vm)

        // Move -> Copy
        vm.selectHistoryRow(f.step)
        vm.setTranslateCopy(true)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(undos(vm), undo + 1)
        guard case let .translate(copyDesign)? = kind(vm, f.step) else { return XCTFail("translate step") }
        XCTAssertTrue(copyDesign.copy)
        let outputs = try XCTUnwrap(vm.session.document.features.node(f.step)?.outputBodyIDs)
        XCTAssertEqual(outputs.count, 1)
        let copyID = outputs[0]
        assertClose(centre(vm, copyID), f.start + SIMD3(10, 0, 0))
        assertClose(centre(vm, f.body), f.start)

        // Copy -> Move
        vm.selectHistoryRow(f.step)
        vm.setTranslateCopy(false)
        vm.applyBodyTool()
        settle(vm)
        XCTAssertEqual(undos(vm), undo + 2)
        XCTAssertNil(vm.session.document.body(with: copyID))
        assertClose(centre(vm, f.body), f.start + SIMD3(10, 0, 0))
    }

    func testTranslateCopyIDsSurviveAddingAndRemovingABody() throws {
        let vm = try makeViewModel()
        let b1 = box(0), b2 = box(20), b3 = box(40)
        record(vm, [b1.node, b2.node, b3.node])
        let o1 = BodyID(), o2 = BodyID()
        let step = FeatureNode(
            name: "Translate Copy",
            kind: .translate(design: TranslateDesign(
                bodies: [b1.ref, b2.ref], start: .zero, end: SIMD3(0, 10, 0), copy: true)),
            outputBodyIDs: [o1, o2])
        record(vm, [step])

        vm.selectHistoryRow(step.id)
        vm.removeTranslateBody(b1.body)
        vm.translateTool?.toggleBody(b3.body)
        vm.applyBodyTool()
        settle(vm)

        let updatedOutputs = try XCTUnwrap(vm.session.document.features.node(step.id)?.outputBodyIDs)
        XCTAssertEqual(updatedOutputs.count, 2)
        XCTAssertEqual(updatedOutputs[0], o2, "surviving body keeps its output ID by body, not position")
        XCTAssertNotEqual(updatedOutputs[1], o1)
        XCTAssertNotEqual(updatedOutputs[1], o2)
    }

    func testTranslateRefusesBodiesMadeLaterInHistory() throws {
        let vm = try makeViewModel()
        let b1 = box(0)
        record(vm, [b1.node])
        let step = FeatureNode(
            name: "Translate",
            kind: .translate(design: TranslateDesign(
                bodies: [b1.ref], start: .zero, end: SIMD3(10, 0, 0), copy: false)),
            outputBodyIDs: [BodyID()])
        record(vm, [step])
        let b2 = box(20)
        record(vm, [b2.node])

        vm.selectHistoryRow(step.id)
        let refusal = vm.translateEditRefusal(b2.body)
        XCTAssertNotNil(refusal)
        XCTAssertEqual(refusal?.contains("Translate"), true)
    }

    func testTranslateCancelLeavesTheStepUnchanged() throws {
        let f = try translatedStep(copy: false)
        let vm = f.vm
        let before = encoded(vm, f.step)
        let undo = undos(vm)

        vm.selectHistoryRow(f.step)
        vm.translateTool?.end = SIMD3(42, 0, 0)
        vm.setTranslateCopy(true)
        vm.cancelBodyTool()
        settle(vm)

        XCTAssertNil(vm.bodyStepEdit)
        XCTAssertNil(vm.translateTool)
        XCTAssertEqual(encoded(vm, f.step), before)
        XCTAssertEqual(undos(vm), undo)
    }
}
