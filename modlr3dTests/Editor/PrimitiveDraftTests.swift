//
//  PrimitiveDraftTests.swift
//  modlr3dTests
//
//  Sizes typed for a primitive in the options window: they count however the
//  edit is left, except by Cancel, and a stale draft is never pushed back.
//

import SwiftData
import XCTest
import simd
@testable import modlr3d

@MainActor
final class PrimitiveDraftTests: XCTestCase {

    private static var retained: [EditorViewModel] = []

    /// Two equal 2 mm boxes, the first one being edited.
    private func editing() throws -> (vm: EditorViewModel, a: BodyID, b: BodyID) {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Primitive Draft")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        let spec = PrimitiveSpec.box(width: 2, depth: 2, height: 2)
        var ids: [BodyID] = []
        for name in ["A", "B"] {
            let id = BodyID()
            ids.append(id)
            vm.session.perform(AddBodyCommand(body: Body(
                id: id, name: name, transform: .identity, primitive: spec,
                euclidMesh: .primitive(spec), revision: 1)))
        }
        vm.selectItemBody(ids[0])
        XCTAssertEqual(vm.primitiveDraft, [2, 2, 2])
        return (vm, ids[0], ids[1])
    }

    private func size(_ vm: EditorViewModel, _ id: BodyID) -> PrimitiveSpec? {
        vm.session.document.body(with: id)?.primitive
    }

    private let typed = PrimitiveSpec.box(width: 5, depth: 2, height: 2)
    private let plain = PrimitiveSpec.box(width: 2, depth: 2, height: 2)

    func testPickingAnotherBodyKeepsWhatWasTyped() throws {
        let (vm, a, b) = try editing()
        vm.primitiveDraft[0] = 5
        vm.selectItemBody(b)
        XCTAssertEqual(size(vm, a), typed)
        XCTAssertEqual(size(vm, b), plain, "the other body is left alone")
        XCTAssertEqual(vm.selection, [a, b], "it joins the first")
        XCTAssertEqual(vm.primitiveDraft, [], "two bodies have no size fields")
    }

    func testAnotherModeKeepsWhatWasTyped() throws {
        let (vm, a, _) = try editing()
        vm.primitiveDraft[0] = 5
        vm.mode = .idle
        XCTAssertEqual(size(vm, a), typed)
        XCTAssertEqual(vm.primitiveDraft, [])
    }

    func testCancelDropsWhatWasTyped() throws {
        let (vm, a, _) = try editing()
        vm.primitiveDraft[0] = 5
        vm.cancelBodyTool()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(size(vm, a), plain)
    }

    /// Undo and Redo of a rename end the edit: they act on the rename, not on
    /// the size being typed.
    func testUndoAndRedoOfARenameDropWhatWasTyped() throws {
        let (vm, a, _) = try editing()
        func name() -> String? { vm.session.document.body(with: a)?.name }
        vm.renameItem(.body(a), to: "Lid")
        XCTAssertEqual(vm.mode, .editingPrimitive(a))
        vm.primitiveDraft[0] = 5
        vm.undo()
        XCTAssertEqual(name(), "A")
        XCTAssertEqual(size(vm, a), plain)
        vm.selectItemBody(a)
        vm.primitiveDraft[0] = 5
        vm.redo()
        XCTAssertEqual(name(), "Lid")
        XCTAssertEqual(size(vm, a), plain)
    }

    func testNothingTypedAddsNoStep() throws {
        let (vm, _, b) = try editing()
        let steps = vm.session.document.features.nodes.count
        vm.selectItemBody(b)
        vm.mode = .idle
        XCTAssertEqual(vm.session.document.features.nodes.count, steps)
    }

    /// The body got its size some other way: the old fields must not undo it.
    func testAStaleDraftIsNotPushed() throws {
        let (vm, a, _) = try editing()
        vm.commitPrimitiveSpec(.box(width: 9, depth: 2, height: 2), for: a)
        vm.mode = .idle
        XCTAssertEqual(size(vm, a), .box(width: 9, depth: 2, height: 2))
    }
}
