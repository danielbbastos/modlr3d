import XCTest
import SwiftData
import Euclid
@testable import modlr3d

/// Union, Subtract and Intersect as a tool, end to end through the editor:
/// the sets, keep toggles, Apply and undo. And G8's "Edit Tool" on a boolean
/// row, which reopens the tool on the step's sets; Apply rewrites the step in
/// place and the rebuild does the CSG.
@MainActor
final class HistoryBooleanEditTests: XCTestCase {
    nonisolated(unsafe) static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "History Boolean Edit Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// A feature-owned 10 mm box at `x`: the primitive node carries the
    /// PLACEMENT (a rebuild drops document-level transforms by design — moves
    /// are `.transform` nodes), and the body's mesh is baked the same way
    /// `evalPrimitive` bakes it, so the tap before any rebuild lands too.
    private func ownedBox(_ vm: EditorViewModel, _ name: String, x: Double) -> (body: BodyID, node: FeatureID) {
        var document = vm.session.document
        var placement = Transform3D.identity
        placement.translation = SIMD3(x, 0, 0)
        let mesh = Mesh.primitive(.box(width: 10, depth: 10, height: 10)).transformed(by: placement.euclid)
        let body = Body(name: name, transform: .identity, euclidMesh: mesh,
                        revision: document.nextRevision())
        let node = FeatureNode(name: name,
                               kind: .primitive(spec: .box(width: 10, depth: 10, height: 10), placement: placement),
                               outputBodyIDs: [body.id])
        vm.session.perform(CompositeCommand(title: name, commands: [
            AddBodyCommand(body: body), AppendFeatureCommand(node: node),
        ]))
        return (body.id, node.id)
    }

    private func volume(_ body: Body) -> Double {
        let p = body.render.positions, idx = body.render.indices
        var six = 0.0
        var i = 0
        while i + 2 < idx.count {
            let a = SIMD3<Double>(p[Int(idx[i])]), b = SIMD3<Double>(p[Int(idx[i + 1])]), c = SIMD3<Double>(p[Int(idx[i + 2])])
            six += simd_dot(a, simd_cross(b, c))
            i += 3
        }
        return abs(six) / 6
    }

    private func tap(_ vm: EditorViewModel, x: Float) {
        vm.handle(.tap(ray: Ray(origin: SIMD3(x, 30, 0), direction: SIMD3(0, -1, 0))))
    }

    /// Wait for the armed tool's preview (or refusal) to land.
    private func previewLands(_ vm: EditorViewModel, file: StaticString = #filePath, line: UInt = #line) async {
        let start = Date()
        while vm.booleanCurrentResult == nil, Date().timeIntervalSince(start) < 30 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(vm.booleanCurrentResult, "preview landed", file: file, line: line)
    }

    /// An exact box (no feature) of `size` centred at `x`.
    private func exactBox(_ vm: EditorViewModel, _ name: String,
                          size: (Double, Double, Double), x: Double) throws -> BodyID {
        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: size.0, depth: size.1, height: size.2), placement: .identity))
        var body = try XCTUnwrap(STEPKit.body(from: brep, name: name, revision: vm.session.document.nextRevision()))
        body.transform = Transform3D(translation: SIMD3(x, 0, 0))
        vm.session.perform(AddBodyCommand(body: body))
        return body.id
    }

    private func exactVolume(_ vm: EditorViewModel, _ id: BodyID) -> Double? {
        vm.session.document.body(with: id)?.brep.map(OCCTKernel.volume)
    }

    /// A (10 mm cube at 0), B (6×6×12 at x 4) overlapping A by 240 mm³.
    private func cutPair(_ vm: EditorViewModel) throws -> (a: BodyID, b: BodyID) {
        let a = try exactBox(vm, "A", size: (10, 10, 10), x: 0)
        let b = try exactBox(vm, "B", size: (6, 6, 12), x: 4)
        return (a, b)
    }

    private func select(_ vm: EditorViewModel, _ ids: [BodyID]) {
        vm.selection = []
        for id in ids { vm.selection.insert(id) }
    }

    // MARK: The tool

    func testArmsWithNothingSelectedAndTapsFillTheSets() async throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        XCTAssertNil(vm.commandBlocker("bool.subtract"))
        vm.armBoolean(.subtract)
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.subtract))
        XCTAssertEqual(vm.activeBodyTool, .subtract)
        XCTAssertTrue(vm.modifyBodyToolArmed)
        XCTAssertFalse(vm.canApplyBodyTool)
        tap(vm, x: -3)
        XCTAssertEqual(vm.booleanTool?.primary, [a])
        tap(vm, x: 6.5)
        XCTAssertEqual(vm.booleanTool?.secondary, [b])
        XCTAssertEqual(vm.selection, [a, b])
        XCTAssertEqual(vm.booleanToolCountText, "2 bodies")
        await previewLands(vm)
        XCTAssertTrue(vm.canApplyBodyTool)
        // An empty tap applies what shows.
        tap(vm, x: 80)
        XCTAssertNil(vm.booleanTool)
        XCTAssertEqual(try XCTUnwrap(exactVolume(vm, a)), 760, accuracy: 0.1)
        XCTAssertNil(vm.session.document.body(with: b))
    }

    func testOneBodyIsNotEnough() throws {
        let vm = try makeViewModel()
        _ = try exactBox(vm, "A", size: (10, 10, 10), x: 0)
        XCTAssertEqual(vm.commandBlocker("bool.union")?.code, "needs_two_bodies")
        vm.armBoolean(.union)
        XCTAssertNil(vm.mode.booleanToolKind)
    }

    func testSubtractKeepingTheCutBodyAddsACopyAndUndoRestoresAll() async throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        select(vm, [a, b])
        vm.armBoolean(.subtract)
        XCTAssertEqual(vm.booleanTool?.primary, [a])
        XCTAssertEqual(vm.booleanTool?.secondary, [b])
        vm.setBooleanKeep(primary: true, true)
        await previewLands(vm)
        vm.applyBodyTool()
        let doc = vm.session.document
        XCTAssertEqual(doc.bodies.count, 2, "A kept, B consumed, the copy added")
        XCTAssertEqual(try XCTUnwrap(exactVolume(vm, a)), 1000, accuracy: 0.1)
        XCTAssertNil(doc.body(with: b))
        let copy = try XCTUnwrap(doc.bodies.first { $0.id != a })
        XCTAssertEqual(try XCTUnwrap(copy.brep.map(OCCTKernel.volume)), 760, accuracy: 0.1)
        XCTAssertEqual(vm.selection, [copy.id], "the result is selected")

        vm.session.undo()
        XCTAssertEqual(vm.session.document.bodies.map(\.id), [a, b])
    }

    func testFlippingASetChangesTheResult() async throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        select(vm, [a, b])
        vm.armBoolean(.subtract)
        await previewLands(vm)
        XCTAssertEqual(try XCTUnwrap(vm.booleanCurrentResult?.bodies?.first?.brep.map(OCCTKernel.volume)),
                       760, accuracy: 0.1)
        // B's badge, then A's: B is cut from, A cuts it.
        vm.flipBooleanBody(b)
        XCTAssertFalse(vm.canApplyBodyTool, "nothing to cut with")
        vm.flipBooleanBody(a)
        XCTAssertEqual(vm.booleanTool?.primary, [b])
        XCTAssertEqual(vm.booleanTool?.secondary, [a])
        await previewLands(vm)
        XCTAssertEqual(try XCTUnwrap(vm.booleanCurrentResult?.bodies?.first?.brep.map(OCCTKernel.volume)),
                       432 - 240, accuracy: 0.1)
        vm.applyBodyTool()
        XCTAssertNil(vm.session.document.body(with: a))
        XCTAssertEqual(try XCTUnwrap(exactVolume(vm, b)), 192, accuracy: 0.1)
    }

    func testIntersectKeepingBothSetsAddsTheSharedPart() async throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        select(vm, [a, b])
        vm.armBoolean(.intersect)
        vm.setBooleanKeep(primary: true, true)
        vm.setBooleanKeep(primary: false, true)
        await previewLands(vm)
        vm.applyBodyTool()
        let doc = vm.session.document
        XCTAssertEqual(doc.bodies.count, 3)
        XCTAssertEqual(try XCTUnwrap(exactVolume(vm, a)), 1000, accuracy: 0.1)
        XCTAssertEqual(try XCTUnwrap(exactVolume(vm, b)), 432, accuracy: 0.1)
        let shared = try XCTUnwrap(doc.bodies.first { $0.id != a && $0.id != b })
        XCTAssertEqual(try XCTUnwrap(shared.brep.map(OCCTKernel.volume)), 240, accuracy: 0.1)
        vm.session.undo()
        XCTAssertEqual(vm.session.document.bodies.map(\.id), [a, b])
    }

    func testUnionJoinsThreeBodiesIntoTheFirst() async throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        let c = try exactBox(vm, "C", size: (6, 6, 12), x: -4)
        select(vm, [a, b, c])
        vm.armBoolean(.union)
        XCTAssertEqual(vm.booleanTool?.primary, [a, b, c])
        await previewLands(vm)
        vm.applyBodyTool()
        XCTAssertEqual(vm.session.document.bodies.map(\.id), [a])
        XCTAssertEqual(try XCTUnwrap(exactVolume(vm, a)), 1000 + 192 + 192, accuracy: 0.1)
        XCTAssertEqual(vm.mode, .selected(a))
        vm.session.undo()
        XCTAssertEqual(vm.session.document.bodies.map(\.id), [a, b, c])
    }

    func testBodiesThatDontMeetSaySoAndCannotApply() async throws {
        let vm = try makeViewModel()
        let a = try exactBox(vm, "A", size: (10, 10, 10), x: 0)
        let far = try exactBox(vm, "Far", size: (4, 4, 4), x: 50)
        select(vm, [a, far])
        vm.armBoolean(.intersect)
        await previewLands(vm)
        let status = try XCTUnwrap(vm.booleanToolStatus)
        XCTAssertTrue(status.isFailure)
        XCTAssertTrue(status.text.contains("overlap"), status.text)
        XCTAssertFalse(vm.canApplyBodyTool)
        vm.armBoolean(.subtract)
        XCTAssertEqual(vm.booleanTool?.primary, [a], "switching kind keeps the picks")
        await previewLands(vm)
        XCTAssertTrue(vm.booleanToolStatus?.text.contains("Far") ?? false)
        vm.applyBodyTool()
        XCTAssertEqual(vm.session.document.bodies.count, 2, "nothing applied")
    }

    func testHidingOrDeletingAPickedBodyPrunesIt() throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        let c = try exactBox(vm, "C", size: (6, 6, 12), x: -4)
        select(vm, [a, b, c])
        vm.armBoolean(.subtract)
        vm.setItemHidden(.body(c), hidden: true)
        XCTAssertEqual(vm.booleanTool?.secondary, [b])
        XCTAssertEqual(vm.selection, [a, b])
        vm.deleteItem(.body(b))
        XCTAssertEqual(vm.booleanTool?.secondary, [])
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.subtract), "the tool stays armed")
        vm.cancelBodyTool()
        XCTAssertNil(vm.booleanTool)
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.selection.isEmpty)
    }

    func testAnUnrelatedChangeKeepsThePreviewAndAPickedOneRefreshesIt() async throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        let c = try exactBox(vm, "C", size: (6, 6, 12), x: 50)
        select(vm, [a, b])
        vm.armBoolean(.subtract)
        await previewLands(vm)
        let request = vm.booleanRequestID
        vm.renameItem(.body(c), to: "Other")
        vm.setItemHidden(.body(c), hidden: true)
        XCTAssertEqual(vm.booleanRequestID, request, "nothing it reads changed")
        XCTAssertTrue(vm.canApplyBodyTool)
        XCTAssertNotNil(vm.booleanCurrentResult)

        vm.renameItem(.body(a), to: "Renamed")
        XCTAssertNotEqual(vm.booleanRequestID, request)
        await previewLands(vm)
        XCTAssertEqual(vm.booleanCurrentResult?.bodies?.first?.name, "Renamed")
        vm.applyBodyTool()
        XCTAssertEqual(vm.session.document.body(with: a)?.name, "Renamed")
        XCTAssertEqual(try XCTUnwrap(exactVolume(vm, a)), 760, accuracy: 0.1)
        XCTAssertEqual(vm.selection, [a])
    }

    func testHidingAFolderUnpicksItsBodies() async throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        let c = try exactBox(vm, "C", size: (6, 6, 12), x: -4)
        let folder = vm.createItemFolder(containing: [.body(c)])
        select(vm, [a, b, c])
        vm.armBoolean(.subtract)
        XCTAssertEqual(vm.booleanTool?.secondary, [b, c])
        vm.setItemFolderHidden(folder, hidden: true)
        XCTAssertEqual(vm.booleanTool?.secondary, [b])
        XCTAssertEqual(vm.selection, [a, b])
        await previewLands(vm)
        XCTAssertTrue(vm.canApplyBodyTool)
    }

    #if DEBUG
    func testChangingThePicksDropsAWaitingApply() async throws {
        EditorViewModel.BooleanRunDebug.reset()
        defer { EditorViewModel.BooleanRunDebug.reset() }
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        let c = try exactBox(vm, "C", size: (6, 6, 12), x: -4)
        select(vm, [a, b])
        EditorViewModel.BooleanRunDebug.buildDelay = 0.2
        vm.armBoolean(.subtract)
        vm.applyBodyTool()
        XCTAssertTrue(vm.isComputingBoolean)
        tap(vm, x: 6.5)
        XCTAssertEqual(vm.booleanTool?.secondary, [])
        XCTAssertFalse(vm.isComputingBoolean, "nothing is left to wait for")

        tap(vm, x: 6.5)
        vm.applyBodyTool()
        XCTAssertTrue(vm.isComputingBoolean)
        tap(vm, x: -6.5)
        XCTAssertEqual(vm.booleanTool?.secondary, [b, c])
        XCTAssertFalse(vm.isComputingBoolean)
        await previewLands(vm)
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.subtract), "shown, not applied")
        XCTAssertEqual(vm.session.document.bodies.count, 3)
    }
    #endif

    func testUnionRefusesGroupsThatAreApart() async throws {
        let vm = try makeViewModel()
        let (a, b) = try cutPair(vm)
        let c = try exactBox(vm, "C", size: (10, 10, 10), x: 60)
        let d = try exactBox(vm, "D", size: (6, 6, 12), x: 64)
        select(vm, [a, b, c, d])
        vm.armBoolean(.union)
        await previewLands(vm)
        XCTAssertEqual(vm.booleanToolStatus?.text, "“A” and “C” aren't connected")
        XCTAssertFalse(vm.canApplyBodyTool)
        // A body between them joins the groups.
        let bridge = try exactBox(vm, "Bridge", size: (60, 4, 4), x: 32)
        vm.selectItemBody(bridge)
        await previewLands(vm)
        XCTAssertNil(vm.booleanToolStatus)
        XCTAssertTrue(vm.canApplyBodyTool)
    }

    func testUnionRefusesBodiesWhoseBoxesMeetButWhoseSolidsDoNot() async throws {
        let vm = try makeViewModel()
        func sphere(_ name: String, _ at: Double) throws -> BodyID {
            let brep = try XCTUnwrap(OCCTKernel.primitiveShape(.sphere(radius: 5), placement: .identity))
            var body = try XCTUnwrap(STEPKit.body(from: brep, name: name, revision: vm.session.document.nextRevision()))
            body.transform = Transform3D(translation: SIMD3(at, at, at))
            vm.session.perform(AddBodyCommand(body: body))
            return body.id
        }
        let a = try sphere("A", 0), b = try sphere("B", 8)
        select(vm, [a, b])
        vm.armBoolean(.union)
        await previewLands(vm)
        XCTAssertTrue(vm.booleanToolStatus?.text.contains("don't all touch") ?? false)
        XCTAssertFalse(vm.canApplyBodyTool)
        vm.applyBodyTool()
        XCTAssertEqual(vm.session.document.bodies.count, 2, "nothing applied")
    }

    func testUnionTakesABodyThatIsAlreadyTwoSolids() async throws {
        let vm = try makeViewModel()
        let bar = try exactBox(vm, "Bar", size: (30, 4, 4), x: 0)
        let gap = try exactBox(vm, "Gap", size: (10, 8, 8), x: 0)
        select(vm, [bar, gap])
        vm.armBoolean(.subtract)
        await previewLands(vm)
        vm.applyBodyTool()
        XCTAssertEqual(try XCTUnwrap(vm.session.document.body(with: bar)?.brep.map(OCCTKernel.solidCount)), 2)
        let end = try exactBox(vm, "End", size: (6, 8, 8), x: 15)
        select(vm, [bar, end])
        vm.armBoolean(.union)
        await previewLands(vm)
        XCTAssertNil(vm.booleanToolStatus, "End joins one of the two")
        XCTAssertTrue(vm.canApplyBodyTool)
    }

    func testFeatureBodiesRecordAStepWithTheirSets() async throws {
        let vm = try makeViewModel()
        let a = ownedBox(vm, "A", x: 0)
        let b = ownedBox(vm, "B", x: 5)
        await vm.session.rebuildsSettled()
        select(vm, [a.body, b.body])
        vm.armBoolean(.subtract)
        vm.setBooleanKeep(primary: false, true)
        await previewLands(vm)
        vm.applyBodyTool()
        let node = try XCTUnwrap(vm.session.document.features.nodes.last)
        guard case let .boolean(kind, target, tools, design?) = node.kind else { return XCTFail("a designed step") }
        XCTAssertEqual(kind, .subtract)
        XCTAssertEqual(target.bodyID, a.body)
        XCTAssertEqual(tools.map(\.bodyID), [b.body])
        XCTAssertTrue(design.keepTools)
        XCTAssertEqual(node.outputBodyIDs, [a.body])
        await vm.session.rebuildsSettled()
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: a.body))), 500, accuracy: 1)
        XCTAssertNotNil(vm.session.document.body(with: b.body), "kept")
        vm.session.undo()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.session.document.features.nodes.count, 2)
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: a.body))), 1000, accuracy: 1)
    }

    // MARK: History "Edit Tool"

    func testEditToolRePicksTheToolBodyAndRebuildsInPlace() async throws {
        let vm = try makeViewModel()
        let a = ownedBox(vm, "A", x: 0)     // x −5…5
        await vm.session.rebuildsSettled()
        let b = ownedBox(vm, "B", x: 40)    // x 35…45, the original tool
        await vm.session.rebuildsSettled()
        let c = ownedBox(vm, "C", x: 5)     // x 0…10, overlaps A by half
        await vm.session.rebuildsSettled()
        let union = FeatureNode(name: "Union", kind: .boolean(
            kind: .union,
            target: BodyRef(producer: a.node, bodyID: a.body),
            tools: [BodyRef(producer: b.node, bodyID: b.body)]), outputBodyIDs: [a.body])
        vm.session.perform(AppendFeatureCommand(node: union))
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.referenceEditLabel(union.id), "Edit Tool")

        XCTAssertTrue(vm.beginReferenceEdit(union.id))
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.union))
        XCTAssertEqual(vm.booleanEditingFeature, union.id)
        XCTAssertEqual(vm.booleanTool?.primary, [a.body, b.body], "the step's bodies")

        // B (shown from the step's input) leaves, C joins.
        tap(vm, x: 40)
        tap(vm, x: 8)
        XCTAssertEqual(vm.booleanTool?.primary, [a.body, c.body])
        await previewLands(vm)
        XCTAssertEqual(volume(try XCTUnwrap(vm.booleanCurrentResult?.bodies?.first)), 1500, accuracy: 1)
        vm.applyBodyTool()
        await vm.session.rebuildsSettled()
        XCTAssertNil(vm.booleanEditingFeature)
        XCTAssertEqual(vm.mode, .selected(a.body))
        guard case let .boolean(kind, target, tools, design)? = vm.session.document.features.node(union.id)?.kind else {
            return XCTFail("boolean node kept")
        }
        XCTAssertEqual(kind, .union)
        XCTAssertEqual(target.bodyID, a.body)
        XCTAssertEqual(tools.map(\.bodyID), [c.body])
        XCTAssertNil(design)
        XCTAssertEqual(vm.session.document.features.nodes.count, 4, "rewritten, not appended")
        XCTAssertNil(vm.session.document.body(with: c.body), "C was consumed as the tool")
        XCTAssertNotNil(vm.session.document.body(with: b.body), "B is a plain body again")
        let result = try XCTUnwrap(vm.session.document.body(with: a.body))
        XCTAssertEqual(volume(result), 1500, accuracy: 1, "two 1000 boxes overlapping by 500")

        // One undo step back to B as the tool.
        vm.session.undo()
        await vm.session.rebuildsSettled()
        guard case let .boolean(_, _, tools0, _)? = vm.session.document.features.node(union.id)?.kind else {
            return XCTFail("boolean node kept")
        }
        XCTAssertEqual(tools0.map(\.bodyID), [b.body])
    }

    func testEditToolKeepingTheTargetChangesTheStepsOutputs() async throws {
        let vm = try makeViewModel()
        let a = ownedBox(vm, "A", x: 0)
        let b = ownedBox(vm, "B", x: 5)
        let cut = FeatureNode(name: "Subtract", kind: .boolean(
            kind: .subtract,
            target: BodyRef(producer: a.node, bodyID: a.body),
            tools: [BodyRef(producer: b.node, bodyID: b.body)]), outputBodyIDs: [a.body])
        await vm.session.rebuildsSettled()
        vm.session.recordAndRebuild([cut], title: "Subtract")
        await vm.session.rebuildsSettled()
        XCTAssertNil(vm.session.document.body(with: b.body))

        XCTAssertTrue(vm.beginReferenceEdit(cut.id))
        XCTAssertEqual(vm.booleanTool?.primary, [a.body])
        XCTAssertEqual(vm.booleanTool?.secondary, [b.body])
        vm.setBooleanKeep(primary: true, true)
        await previewLands(vm)
        vm.applyBodyTool()
        await vm.session.rebuildsSettled()
        let node = try XCTUnwrap(vm.session.document.features.node(cut.id))
        XCTAssertEqual(node.outputBodyIDs.count, 1)
        let copy = try XCTUnwrap(node.outputBodyIDs.first)
        XCTAssertNotEqual(copy, a.body)
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: a.body))), 1000, accuracy: 1)
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: copy))), 500, accuracy: 1)

        vm.session.undo()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.session.document.features.node(cut.id)?.outputBodyIDs, [a.body])
        XCTAssertNil(vm.session.document.body(with: copy))
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: a.body))), 500, accuracy: 1)
    }

    /// A cut of A by B (half of A goes), rebuilt. `agent` records it as the
    /// agent does: an output id of its own, not the target's.
    private func cutStep(_ vm: EditorViewModel, agent: Bool = false) async
        -> (a: (body: BodyID, node: FeatureID), b: (body: BodyID, node: FeatureID), step: FeatureID) {
        let a = ownedBox(vm, "A", x: 0)
        let b = ownedBox(vm, "B", x: 5)
        let cut = FeatureNode(name: "Subtract", kind: .boolean(
            kind: .subtract,
            target: BodyRef(producer: a.node, bodyID: a.body),
            tools: [BodyRef(producer: b.node, bodyID: b.body)]), outputBodyIDs: [agent ? BodyID() : a.body])
        await vm.session.rebuildsSettled()
        vm.session.recordAndRebuild([cut], title: "Subtract")
        await vm.session.rebuildsSettled()
        return (a, b, cut.id)
    }

    func testEditToolClosesWhenItsHistoryChanges() async throws {
        let vm = try makeViewModel()
        let other = ownedBox(vm, "Other", x: 80)
        let (a, _, step) = await cutStep(vm)
        let late = ownedBox(vm, "Late", x: 60)
        await vm.session.rebuildsSettled()

        // Changes that leave the step's inputs alone keep the edit.
        XCTAssertTrue(vm.beginReferenceEdit(step))
        vm.renameFeature(a.node, to: "Base")
        vm.setItemHidden(.body(late.body), hidden: true)
        vm.deleteFeature(late.node)
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.booleanEditingFeature, step)
        await previewLands(vm)
        XCTAssertTrue(vm.canApplyBodyTool)

        // A size its target was built from.
        var placement = Transform3D.identity
        placement.translation = SIMD3(0, 0, 0)
        vm.session.editFeature(a.node, to: .primitive(spec: .box(width: 10, depth: 10, height: 20), placement: placement))
        await vm.session.rebuildsSettled()
        XCTAssertNil(vm.booleanEditingFeature)
        XCTAssertNil(vm.booleanTool)
        XCTAssertEqual(vm.mode, .idle)

        // A body the step does not read, but shows and could pick.
        XCTAssertTrue(vm.beginReferenceEdit(step))
        placement.translation = SIMD3(80, 0, 0)
        vm.session.editFeature(other.node, to: .primitive(spec: .box(width: 10, depth: 10, height: 20), placement: placement))
        await vm.session.rebuildsSettled()
        XCTAssertNil(vm.booleanTool)

        // The step itself.
        XCTAssertTrue(vm.beginReferenceEdit(step))
        vm.deleteFeature(step)
        await vm.session.rebuildsSettled()
        XCTAssertNil(vm.booleanTool)
        XCTAssertEqual(vm.mode, .idle)
    }

    func testPickingAnotherKindRetypesTheEditedStep() async throws {
        let vm = try makeViewModel()
        let (a, b, step) = await cutStep(vm)
        XCTAssertTrue(vm.beginReferenceEdit(step))
        XCTAssertNil(vm.commandBlocker("bool.intersect"), "the step's bodies count, one is in the design")
        XCTAssertTrue(vm.runCommand("bool.intersect"))
        XCTAssertEqual(vm.booleanEditingFeature, step)
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.intersect))
        XCTAssertEqual(vm.booleanTool?.primary, [a.body])
        XCTAssertEqual(vm.booleanTool?.secondary, [b.body])
        vm.armBoolean(.union)
        XCTAssertEqual(vm.booleanTool?.primary, [a.body, b.body])
        vm.selectHistoryRow(step)
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.union), "its row tapped again keeps what is not applied yet")
        await previewLands(vm)
        XCTAssertEqual(volume(try XCTUnwrap(vm.booleanCurrentResult?.bodies?.first)), 1500, accuracy: 1)
        vm.applyBodyTool()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.session.document.features.nodes.count, 3, "rewritten, not appended")
        guard case .boolean(.union, _, _, _)? = vm.session.document.features.node(step)?.kind else {
            return XCTFail("the step is a union now")
        }
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: a.body))), 1500, accuracy: 1)
    }

    func testEditToolOpensOnItsBodiesWhileTheResultIsIsolated() async throws {
        let vm = try makeViewModel()
        let (a, b, step) = await cutStep(vm)
        vm.selection = [a.body]
        vm.enterIsolate()
        XCTAssertTrue(vm.beginReferenceEdit(step))
        XCTAssertEqual(vm.booleanTool?.primary, [a.body])
        XCTAssertEqual(vm.booleanTool?.secondary, [b.body])
    }

    func testEditingAnAgentStepDrawsTheTargetUncut() async throws {
        let vm = try makeViewModel()
        let (a, _, step) = await cutStep(vm, agent: true)
        XCTAssertEqual(volume(try XCTUnwrap(vm.session.document.body(with: a.body))), 500, accuracy: 1)
        XCTAssertTrue(vm.beginReferenceEdit(step))
        vm.removeBooleanBody(a.body)
        let drawn = vm.scene.bodies.filter { $0.id == a.body }
        XCTAssertEqual(drawn.count, 1)
        XCTAssertEqual(try XCTUnwrap(drawn.first).renderMesh.localAABB.max.x, 5, accuracy: 1e-3)
    }

    func testABodyCreatedAfterTheBooleanIsRefusedAndCancelDropsTheEdit() throws {
        let vm = try makeViewModel()
        let a = ownedBox(vm, "A", x: 0)
        let b = ownedBox(vm, "B", x: 40)
        let union = FeatureNode(name: "Union", kind: .boolean(
            kind: .union,
            target: BodyRef(producer: a.node, bodyID: a.body),
            tools: [BodyRef(producer: b.node, bodyID: b.body)]), outputBodyIDs: [a.body])
        vm.session.perform(AppendFeatureCommand(node: union))
        let late = ownedBox(vm, "Late", x: 20) // after the boolean in history

        XCTAssertTrue(vm.beginReferenceEdit(union.id))
        tap(vm, x: 20)
        XCTAssertEqual(vm.booleanEditingFeature, union.id, "still editing — the late body was refused")
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertFalse(vm.booleanTool?.contains(late.body) ?? true)
        guard case let .boolean(_, _, tools, _)? = vm.session.document.features.node(union.id)?.kind else {
            return XCTFail("boolean node kept")
        }
        XCTAssertEqual(tools.map(\.bodyID), [b.body])
        XCTAssertNotNil(vm.session.document.body(with: late.body))

        vm.cancelBooleanPicking()
        XCTAssertNil(vm.booleanEditingFeature)
        XCTAssertEqual(vm.mode, .idle)
    }
}
