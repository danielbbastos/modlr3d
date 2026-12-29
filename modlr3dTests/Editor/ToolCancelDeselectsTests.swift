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

    // MARK: - Part A: Shell opens preselected faces

    private func occtBox(_ vm: EditorViewModel, name: String = "Block",
                         size: Double = 10, at translation: SIMD3<Double> = .zero) throws -> Body {
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: size, depth: size, height: size), placement: .identity))
        var body = try XCTUnwrap(STEPKit.body(from: brep, name: name, revision: 1))
        body.transform.translation = translation
        vm.session.perform(AddBodyCommand(body: body))
        return body
    }

    #if DEBUG
    func testShellFromFacePaletteOpensSelectedFace() throws {
        let vm = try makeViewModel()
        let box = try occtBox(vm)
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.mode, .faceSelected(box.id))

        let palette = ToolPaletteView(viewModel: vm)
        XCTAssertTrue(palette.runFaceSubmenuShell())

        XCTAssertEqual(vm.mode, .pickingShellFaces)
        XCTAssertEqual(vm.shellBodyID, box.id)
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
        XCTAssertEqual(vm.shellSelectedFaces[0].normal.y, 1, accuracy: 1e-4)
        XCTAssertNotNil(vm.shellArrowState)
    }
    #endif

    func testShellCommandOpensSelectedFace() throws {
        let vm = try makeViewModel()
        let box = try occtBox(vm)
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.mode, .faceSelected(box.id))

        XCTAssertTrue(vm.runCommand("model.shell"))

        XCTAssertEqual(vm.mode, .pickingShellFaces)
        XCTAssertEqual(vm.shellBodyID, box.id)
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
    }

    func testShellOpensTwoPickedFacesOnOneBody() throws {
        let vm = try makeViewModel()
        let box = try occtBox(vm)
        let topHit = try XCTUnwrap(HitTester.pickBody(
            ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0)), in: vm.scene))
        let sideHit = try XCTUnwrap(HitTester.pickBody(
            ray: Ray(origin: SIMD3(20, 5, 0), direction: SIMD3(-1, 0, 0)), in: vm.scene))
        let topFace = try XCTUnwrap(FaceTopology.planarFace(in: box.render, seedTriangle: topHit.triangleIndex))
        let sideFace = try XCTUnwrap(FaceTopology.planarFace(in: box.render, seedTriangle: sideHit.triangleIndex))
        vm.mixedPick = MixedPick(faces: [
            .init(bodyID: box.id, meshRevision: box.meshRevision, triangles: topFace.triangles),
            .init(bodyID: box.id, meshRevision: box.meshRevision, triangles: sideFace.triangles),
        ])

        vm.beginShell()

        XCTAssertEqual(vm.shellBodyID, box.id)
        XCTAssertEqual(vm.shellSelectedFaces.count, 2)
    }

    func testShellWithWholeBodySelectedStaysClosed() throws {
        let vm = try makeViewModel()
        let box = selectedBox(vm)
        vm.beginShell()
        XCTAssertEqual(vm.shellBodyID, box.id)
        XCTAssertTrue(vm.shellSelectedFaces.isEmpty)
    }

    func testShellWithPendingOffsetDistanceOpensFaceWithoutOffsettingBody() throws {
        let vm = try makeViewModel()
        let box = try occtBox(vm)
        let volumeBefore = OCCTKernel.volume(try XCTUnwrap(box.brep))
        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))
        XCTAssertEqual(vm.mode, .faceSelected(box.id))
        if var context = vm.toolContext {
            context.kind = .extrude(distance: 3)
            vm.toolContext = context
        }

        vm.beginShell()

        XCTAssertEqual(vm.shellBodyID, box.id)
        XCTAssertEqual(vm.shellSelectedFaces.count, 1)
        let after = try XCTUnwrap(vm.session.document.body(with: box.id)?.brep)
        XCTAssertEqual(OCCTKernel.volume(after), volumeBefore, accuracy: 1e-4)
    }

    func testShellWithCurvedFaceOnlyStartsClosedWithMessage() throws {
        let vm = try makeViewModel()
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .cylinder(radius: 5, height: 10), placement: .identity))
        let cyl = try XCTUnwrap(STEPKit.body(from: brep, name: "Cyl", revision: 1))
        vm.session.perform(AddBodyCommand(body: cyl))
        let sideHit = try XCTUnwrap(HitTester.pickBody(
            ray: Ray(origin: SIMD3(20, 5, 0), direction: SIMD3(-1, 0, 0)), in: vm.scene))
        let curvedTris = try XCTUnwrap(vm.pickedFaceTriangles(body: cyl, seedTriangle: sideHit.triangleIndex))
        vm.mixedPick = MixedPick(faces: [
            .init(bodyID: cyl.id, meshRevision: cyl.meshRevision, triangles: curvedTris),
        ])

        vm.beginShell()

        XCTAssertEqual(vm.shellBodyID, cyl.id)
        XCTAssertTrue(vm.shellSelectedFaces.isEmpty)
        XCTAssertTrue(vm.errorMessage?.contains("Only flat faces can be opened") == true)
    }

    func testShellWithFacesOnTwoBodiesLeavesNoBodyChosen() throws {
        let vm = try makeViewModel()
        let a = try occtBox(vm, name: "A", at: .zero)
        let b = try occtBox(vm, name: "B", at: SIMD3(20, 0, 0))
        let hitA = try XCTUnwrap(HitTester.pickBody(
            ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0)), in: vm.scene))
        let hitB = try XCTUnwrap(HitTester.pickBody(
            ray: Ray(origin: SIMD3(20, 20, 0), direction: SIMD3(0, -1, 0)), in: vm.scene))
        vm.mixedPick = MixedPick(faces: [
            .init(bodyID: a.id, meshRevision: a.meshRevision, triangles: [hitA.triangleIndex]),
            .init(bodyID: b.id, meshRevision: b.meshRevision, triangles: [hitB.triangleIndex]),
        ])

        vm.beginShell()

        XCTAssertNil(vm.shellBodyID)
        XCTAssertTrue(vm.shellSelectedFaces.isEmpty)
    }
}
