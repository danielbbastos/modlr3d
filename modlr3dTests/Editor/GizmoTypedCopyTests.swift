//
//  GizmoTypedCopyTests.swift
//  modlr3dTests
//
//  The Copy badge applies to a TYPED gizmo move as it does to a drag
//  (iPad, 2026-09-14): with Copy on, a distance typed on an arrow moves a
//  duplicate and leaves the original where it was.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class GizmoTypedCopyTests: XCTestCase {
    nonisolated(unsafe) private static var retainedViewModels: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Typed Copy Test")
        context.insert(project)
        let viewModel = EditorViewModel(project: project, modelContext: context)
        Self.retainedViewModels.append(viewModel)
        return viewModel
    }

    @discardableResult
    private func addBox(to viewModel: EditorViewModel, name: String) -> Body {
        var document = viewModel.session.document // nextRevision is mutating
        let body = Body(
            name: name,
            transform: .identity,
            euclidMesh: .primitive(.box(width: 2, depth: 2, height: 2)),
            revision: document.nextRevision()
        )
        viewModel.session.perform(AddBodyCommand(body: body))
        return body
    }

    func testTypedDistanceWithCopyOnMovesADuplicateAndLeavesTheOriginal() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        vm.selection = [box.id]
        vm.mode = .selected(box.id)
        vm.copyOnDrag = true
        let undoBefore = vm.session.undoStack.undoCommands.count

        vm.beginAxisDistanceEntry(.xAxis)
        XCTAssertEqual(vm.axisEntryPart, .xAxis)
        vm.commitAxisMove(distance: 5)

        let bodies = vm.session.document.bodies
        XCTAssertEqual(bodies.count, 2, "Copy on: the typed move adds a duplicate")
        let original = try XCTUnwrap(bodies.first { $0.id == box.id })
        XCTAssertEqual(original.transform.translation, .zero, "the original stays put")
        let copy = try XCTUnwrap(bodies.first { $0.id != box.id })
        XCTAssertEqual(copy.transform.translation.x, 5, accuracy: 1e-9)
        XCTAssertEqual(copy.transform.translation.y, 0, accuracy: 1e-9)
        XCTAssertEqual(vm.selection, [copy.id], "the copy is what is selected afterwards")
        XCTAssertTrue(vm.copyOnDrag, "Copy stays on after a use")
        XCTAssertNil(vm.axisEntryPart)
        // Same history shape as a dragged copy: the Copy step, then the Move.
        XCTAssertEqual(vm.session.undoStack.undoCommands.count - undoBefore, 2)
    }

    /// Tapping an arrow while a ring's angle field is open swaps the field;
    /// both number pads used to stay up, one over the other.
    func testOnlyOneValueEntryIsOpenAtATime() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        vm.selection = [box.id]
        vm.mode = .selected(box.id)

        vm.beginAngleEntry(.yRing)
        XCTAssertEqual(vm.angleEntryPart, .yRing)
        vm.beginAxisDistanceEntry(.zAxis)
        XCTAssertEqual(vm.axisEntryPart, .zAxis)
        XCTAssertNil(vm.angleEntryPart)
        XCTAssertNil(vm.rotationOrbit)

        vm.beginAngleEntry(.xRing)
        XCTAssertEqual(vm.angleEntryPart, .xRing)
        XCTAssertNil(vm.axisEntryPart)
    }

    func testTypedDistanceWithCopyOffMovesTheOriginal() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        vm.selection = [box.id]
        vm.mode = .selected(box.id)
        vm.beginAxisDistanceEntry(.yAxis)
        vm.commitAxisMove(distance: 3)
        XCTAssertEqual(vm.session.document.bodies.count, 1)
        XCTAssertEqual(vm.session.document.bodies[0].transform.translation.y, 3, accuracy: 1e-9)
    }

    func testTypedAngleWithCopyOnRotatesADuplicate() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        vm.selection = [box.id]
        vm.mode = .selected(box.id)
        vm.copyOnDrag = true
        vm.beginAngleEntry(.yRing)
        vm.commitAngleRotate(degrees: 90)
        XCTAssertEqual(vm.session.document.bodies.count, 2, "Copy on: the typed rotation turns a duplicate")
        XCTAssertTrue(vm.copyOnDrag)
    }

    func testCopyStaysOnAcrossTwoTypedMovesAndEachMakesACopy() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        vm.selection = [box.id]
        vm.mode = .selected(box.id)
        vm.copyOnDrag = true
        vm.beginAxisDistanceEntry(.xAxis)
        vm.commitAxisMove(distance: 5)
        let first = try XCTUnwrap(vm.selection.first)
        XCTAssertNotEqual(first, box.id)
        vm.beginAxisDistanceEntry(.xAxis)
        vm.commitAxisMove(distance: 5)
        XCTAssertEqual(vm.session.document.bodies.count, 3, "each use adds another copy")
        XCTAssertTrue(vm.copyOnDrag)
        let second = try XCTUnwrap(vm.selection.first)
        XCTAssertFalse([box.id, first].contains(second), "the newest copy is selected")
    }

    func testCopyStaysOnAcrossTwoDragsAndEachMakesACopy() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        vm.selection = [box.id]
        vm.mode = .selected(box.id)
        vm.copyOnDrag = true
        for _ in 0..<2 {
            vm.beginMove()
            vm.updateMove(delta: SIMD3(3, 0, 0))
            vm.endMove()
        }
        XCTAssertEqual(vm.session.document.bodies.count, 3)
        XCTAssertTrue(vm.copyOnDrag)
        XCTAssertEqual(vm.selection.count, 1)
        XCTAssertFalse(vm.selection.contains(box.id))
    }

    /// A touch on a handle, or a drag that snaps back, leaves no duplicate.
    func testADragThatMovesNothingLeavesNoCopy() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        vm.selection = [box.id]
        vm.mode = .selected(box.id)
        vm.copyOnDrag = true
        let undoBefore = vm.session.undoStack.undoCommands.count
        vm.beginMove()
        vm.endMove()
        vm.beginMove()
        vm.updateMove(delta: SIMD3(3, 0, 0))
        vm.updateMove(delta: .zero)
        vm.endMove()
        XCTAssertEqual(vm.session.document.bodies.map(\.id), [box.id])
        XCTAssertEqual(vm.selection, [box.id], "the original is selected again")
        XCTAssertEqual(vm.mode, .selected(box.id))
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore)
        XCTAssertFalse(vm.session.undoStack.canRedo)
        XCTAssertTrue(vm.copyOnDrag)
        // The next real drag still copies.
        vm.beginMove()
        vm.updateMove(delta: SIMD3(3, 0, 0))
        vm.endMove()
        XCTAssertEqual(vm.session.document.bodies.count, 2)
    }

    /// A ring nudged less than a snap step, or turned out and back, is still
    /// where it was, also when the pivot is far from the bodies' origins.
    func testARingDragThatSnapsBackLeavesNoCopy() throws {
        let vm = try makeViewModel()
        let ids = Set([SIMD3(0.1, 0.7, 0.3), SIMD3(7.3, 0.2, -3.1)].enumerated().map { index, position in
            var document = vm.session.document // nextRevision is mutating
            let body = Body(
                name: "Block \(index)",
                transform: Transform3D(translation: position,
                                       rotation: simd_quatd(angle: 0.37, axis: simd_normalize(SIMD3(1, 2, 3)))),
                euclidMesh: .primitive(.box(width: 2, depth: 2, height: 2)),
                revision: document.nextRevision())
            vm.session.perform(AddBodyCommand(body: body))
            return body.id
        })
        vm.selection = ids
        vm.copyOnDrag = true
        let undoBefore = vm.session.undoStack.undoCommands.count
        let before = vm.session.document.bodies.map(\.transform)
        for angles in [[0], [30, 0], [90, 360]] as [[Double]] {
            for ring in [GizmoPart.xRing, .yRing, .zRing] {
                vm.beginMove()
                XCTAssertEqual(vm.session.document.bodies.count, 4)
                for angle in angles { vm.applyRotation(part: ring, degrees: angle) }
                vm.endMove()
                XCTAssertEqual(vm.session.document.bodies.map(\.transform), before, "\(ring) \(angles)")
                XCTAssertEqual(vm.selection, ids)
                XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore)
            }
        }
        // A real turn still copies.
        vm.beginMove()
        vm.applyRotation(part: .yRing, degrees: 30)
        vm.endMove()
        XCTAssertEqual(vm.session.document.bodies.count, 4)
    }

    /// Taking back an unmoved copy brings the whole pick back: the order the
    /// bodies were picked in, and the faces picked beside them.
    func testTakingBackACopyRestoresTheMixedPick() throws {
        let vm = try makeViewModel()
        let a = addBox(to: vm, name: "A")
        let b = addBox(to: vm, name: "B")
        let c = addBox(to: vm, name: "C")
        vm.selection = [b.id]
        vm.selection.insert(a.id)
        vm.mode = .selected(a.id)
        let pick = MixedPick(faces: [.init(bodyID: c.id, meshRevision: c.meshRevision, triangles: [0])])
        vm.mixedPick = pick
        XCTAssertEqual(vm.selectionOrder, [b.id, a.id])
        vm.copyOnDrag = true
        vm.beginMove()
        XCTAssertEqual(vm.session.document.bodies.count, 5)
        vm.endMove()
        XCTAssertEqual(vm.session.document.bodies.map(\.id), [a.id, b.id, c.id])
        XCTAssertEqual(vm.selectionOrder, [b.id, a.id])
        XCTAssertEqual(vm.mixedPick, pick)
        XCTAssertEqual(vm.mode, .selected(a.id))
        XCTAssertTrue(vm.copyOnDrag)
    }

    /// Items rows and a Pencil double-tap switch the kind of selection too.
    func testCopySurvivesSwitchingTheKindOfSelection() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        let image = InsertedImage(name: "I", plane: .ground, width: 4, height: 4, opacity: 1, imageData: Data())
        vm.session.perform(AddImageCommand(image: image))
        let line = UUID()
        vm.session.perform(AddSketchCommand(sketch: Sketch(
            name: "S", plane: .ground, entities: [.line(id: line, a: SIMD2(20, 0), b: SIMD2(26, 0))])))
        vm.selection = [box.id]
        vm.mode = .selected(box.id)
        vm.copyOnDrag = true
        vm.selectImageItem(image.id)
        XCTAssertEqual(vm.selectedImageID, image.id)
        XCTAssertTrue(vm.copyOnDrag, "body to image")
        vm.selectItemBody(box.id)
        XCTAssertEqual(vm.selection, [box.id])
        XCTAssertTrue(vm.copyOnDrag, "image to body")
        vm.selectImageItem(image.id)
        vm.tapInput = .pencil
        vm.handle(.doubleTap(ray: Ray(origin: SIMD3(23, 10, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertNil(vm.selectedImageID)
        XCTAssertEqual(vm.selectedSketchEntityIDs, [line])
        XCTAssertTrue(vm.copyOnDrag, "image to sketch line")
    }

    /// A selection box can swap bodies for sketch shapes and back; one
    /// around nothing switches Copy off.
    func testCopySurvivesASelectionBoxAroundAnotherKind() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        let line = UUID()
        vm.session.perform(AddSketchCommand(sketch: Sketch(
            name: "S", plane: .ground, entities: [.line(id: line, a: SIMD2(20, 0), b: SIMD2(26, 0))])))
        func select(from x0: Double, to x1: Double) {
            vm.performAreaSelect(dragStart: SIMD2(x0, -5), dragEnd: SIMD2(x1, 5)) {
                SIMD2(Double($0.x), Double($0.z))
            }
        }
        vm.selection = [box.id]
        vm.mode = .selected(box.id)
        vm.copyOnDrag = true
        select(from: 18, to: 28)
        XCTAssertTrue(vm.selection.isEmpty)
        XCTAssertEqual(vm.selectedSketchEntityIDs, [line])
        XCTAssertTrue(vm.copyOnDrag, "body to sketch line")
        vm.modelSketchMoveToolArmed = true
        select(from: -5, to: 5)
        XCTAssertEqual(vm.selection, [box.id])
        XCTAssertFalse(vm.modelSketchMoveToolArmed)
        XCTAssertTrue(vm.copyOnDrag, "armed sketch line to body")
        select(from: 50, to: 60)
        XCTAssertTrue(vm.selection.isEmpty)
        XCTAssertFalse(vm.copyOnDrag)
    }

    /// With Move armed on a sketch shape, every way of getting to a body
    /// keeps Copy on; Move ending with no body or image selected drops it.
    func testCopySurvivesEveryWayFromAnArmedSketchShapeToABody() throws {
        let savedClipboard = EditorClipboard.content
        defer { EditorClipboard.content = savedClipboard }
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        let line = UUID()
        vm.session.perform(AddSketchCommand(sketch: Sketch(
            name: "S", plane: .ground, entities: [.line(id: line, a: SIMD2(20, 0), b: SIMD2(26, 0))])))
        let node = FeatureNode(
            name: "Block",
            kind: .primitive(spec: .box(width: 2, depth: 2, height: 2), placement: .identity),
            outputBodyIDs: [box.id])
        vm.session.preview { $0.features.nodes.append(node) }
        vm.selection = [box.id]
        XCTAssertTrue(vm.copySelection())
        vm.presentSelectThrough(ray: Ray(origin: SIMD3(0, 10, 0.3), direction: SIMD3(0, -1, 0)))
        let candidates = try XCTUnwrap(vm.selectThroughCandidates)
        let face = try XCTUnwrap(candidates.first { if case .face = $0.target { return true }; return false })

        func arm() {
            vm.cancelTool()
            vm.selection = []
            vm.mode = .idle
            vm.selectedSketchEntityIDs = [line]
            vm.modelSketchMoveToolArmed = true
            vm.copyOnDrag = true
        }
        let ways: [(name: String, go: () -> Void)] = [
            ("Items row", { vm.selectItemBody(box.id) }),
            ("long-press body", { vm.chooseSelectThrough(box.id) }),
            ("long-press face", { vm.chooseSelectThrough(face) }),
            ("box around both", {
                vm.performAreaSelect(dragStart: SIMD2(-5, -5), dragEnd: SIMD2(30, 5)) {
                    SIMD2(Double($0.x), Double($0.z))
                }
            }),
            ("History row", { vm.selectFeature(node.id) }),
            ("paste", { _ = vm.paste() }),
        ]
        for way in ways {
            arm()
            way.go()
            XCTAssertFalse(vm.selection.isEmpty, way.name)
            XCTAssertFalse(vm.modelSketchMoveToolArmed, way.name)
            XCTAssertTrue(vm.copyOnDrag, way.name)
        }
        arm()
        vm.modelSketchMoveToolArmed = false
        XCTAssertFalse(vm.copyOnDrag, "Move ended on the shape itself")
    }

    /// Going from a sketch shape straight to a body keeps Copy on; a tap on
    /// nothing switches it off.
    func testCopySurvivesATapFromASketchShapeToABody() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        let line = UUID()
        vm.session.perform(AddSketchCommand(sketch: Sketch(
            name: "S", plane: .ground, entities: [.line(id: line, a: SIMD2(20, 0), b: SIMD2(26, 0))])))
        vm.selectedSketchEntityIDs = [line]
        vm.modelSketchMoveToolArmed = true
        vm.copyOnDrag = true
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 10, 0.3), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.selection, [box.id])
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty)
        XCTAssertTrue(vm.copyOnDrag)
        vm.handle(.tap(ray: Ray(origin: SIMD3(100, 10, 100), direction: SIMD3(0, -1, 0))))
        XCTAssertTrue(vm.selection.isEmpty)
        XCTAssertFalse(vm.copyOnDrag)
    }

    func testCopySwitchesOffWhenTheSelectionEmpties() throws {
        let vm = try makeViewModel()
        let box = addBox(to: vm, name: "Block")
        vm.selection = [box.id]
        vm.copyOnDrag = true
        vm.selection = []
        XCTAssertFalse(vm.copyOnDrag)
    }
}
