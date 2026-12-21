//
//  ToolCancelDeselectsTests.swift
//  modlr3dTests
//
//  A tool closed by its Cancel leaves nothing selected (2026-12-16): no body
//  handed back for another tap to drop, no face sub-selection left over.
//

import XCTest
import SwiftData
import simd
import Euclid
@testable import modlr3d

@MainActor
final class ToolCancelDeselectsTests: XCTestCase {
    private static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Tool Cancel Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// A 2 mm box on the ground, selected (x,z in −1…1, y in 0…2).
    private func selectedBox(_ vm: EditorViewModel) -> Body {
        var document = vm.session.document
        let body = Body(name: "Block", transform: .identity,
                        euclidMesh: .primitive(.box(width: 2, depth: 2, height: 2)),
                        revision: document.nextRevision())
        vm.session.perform(AddBodyCommand(body: body))
        vm.selection = [body.id]
        vm.mode = .selected(body.id)
        return body
    }

    private func assertNothingSelected(_ vm: EditorViewModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(vm.selection.isEmpty, "Cancel leaves nothing selected", file: file, line: line)
        XCTAssertEqual(vm.mode, .idle, file: file, line: line)
        XCTAssertNil(vm.toolContext, file: file, line: line)
    }

    func testCancelBlendDeselects() throws {
        let vm = try makeViewModel()
        _ = selectedBox(vm)
        vm.beginBlend(.fillet)
        XCTAssertEqual(vm.mode, .pickingBlendEdges(.fillet))
        vm.cancelBlend()
        assertNothingSelected(vm)
    }

    func testCancelShellDeselects() throws {
        let vm = try makeViewModel()
        _ = selectedBox(vm)
        vm.beginShell()
        XCTAssertEqual(vm.mode, .pickingShellFaces)
        vm.cancelShell()
        assertNothingSelected(vm)
    }

    func testCancelDeleteFaceDeselects() throws {
        let vm = try makeViewModel()
        _ = selectedBox(vm)
        vm.beginDeleteFace()
        XCTAssertEqual(vm.mode, .pickingDeleteFaces)
        vm.cancelDeleteFace()
        assertNothingSelected(vm)
    }

    func testCancelReplaceFaceDeselects() throws {
        let vm = try makeViewModel()
        _ = selectedBox(vm)
        vm.beginReplaceFace()
        XCTAssertEqual(vm.mode, .pickingReplaceFace)
        vm.cancelReplaceFace()
        assertNothingSelected(vm)
    }

    func testCancelImprintDeselects() throws {
        let vm = try makeViewModel()
        let box = selectedBox(vm)
        vm.beginImprint()
        XCTAssertEqual(vm.mode, .pickingImprintSketch(target: box.id))
        vm.cancelImprint()
        assertNothingSelected(vm)
    }

    /// The face bar's Cancel (push/pull / Offset Face): `cancelTool` closes the
    /// tool, `finishToolCancel` drops the body the face tap selected.
    func testCancelFaceToolDeselects() throws {
        let vm = try makeViewModel()
        let box = selectedBox(vm)
        vm.selection = []
        vm.mode = .idle
        vm.handle(.tap(ray: Ray(origin: SIMD3(0.3, 10, 0.3), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.mode, .faceSelected(box.id))
        XCTAssertNotNil(vm.toolContext)
        vm.cancelTool()
        vm.finishToolCancel()
        assertNothingSelected(vm)
    }

    /// The internal resets keep their contract: arming another tool does not
    /// clear what the new tool is about to act on.
    func testArmingAnotherToolKeepsSelection() throws {
        let vm = try makeViewModel()
        let box = selectedBox(vm)
        vm.beginShell()
        vm.beginDeleteFace()
        XCTAssertEqual(vm.selection, [box.id])
        XCTAssertEqual(vm.deleteFaceBodyID, box.id)
    }
}
