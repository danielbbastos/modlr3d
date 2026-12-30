//
//  HistoryRowTests.swift
//  modlr3dTests
//
//  The History panel's one-line rows: what each says it worked on, its main
//  value, its tool's icon, which kinds reopen in their tool, the selected
//  row across edits and deletes, and where a tap on a row goes.
//

import Euclid
import SwiftData
import XCTest
import simd
@testable import modlr3d

@MainActor
final class HistoryRowTests: XCTestCase {
    nonisolated(unsafe) static var retained: [EditorViewModel] = []

    // MARK: Pure values

    private let sketchA = SketchID()
    private let sketchB = SketchID()
    private let body = BodyRef(producer: FeatureID(), bodyID: BodyID())

    private func profile(_ sketch: SketchID) -> ProfileRef {
        ProfileRef(sketchID: sketch, entityIDs: [], holeEntityIDs: [], seedPoint: .zero)
    }

    private func detail(_ kind: FeatureKind) -> String? {
        EditorViewModel.historyDetail(
            kind,
            sketchName: { [sketchA, sketchB] id in id == sketchA ? "Base" : id == sketchB ? "Top" : nil },
            bodyName: { [body] id in id == body.bodyID ? "Bracket" : nil })
    }

    private func extrude(_ profiles: [ProfileRef], distance: Double = 10) -> FeatureKind {
        .extrude(profile: profiles[0], plane: PlaneRef(source: .ground), distance: Expr(value: distance),
                 symmetric: false, boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                 extraProfiles: Array(profiles.dropFirst()))
    }

    private var face: FaceRef {
        FaceRef(body: body, creator: body.producer, role: .cylinderSide,
                signature: FaceSignature(kind: .planar, normal: SIMD3(0, 1, 0), centroid: .zero, area: 1,
                                         planeOffset: 0))
    }

    func testDetailNamesWhatTheStepWorkedOn() {
        XCTAssertEqual(detail(extrude([profile(sketchA)])), "Base")
        XCTAssertEqual(detail(extrude([profile(sketchA), profile(sketchA)])), "Base", "one sketch")
        XCTAssertEqual(detail(extrude([profile(sketchA), profile(sketchB)])), "2 profiles")
        XCTAssertEqual(detail(.loft(sections: [profile(sketchA), profile(sketchB), profile(sketchA)],
                                    boolean: BooleanIntent(op: .newBody, resolvedTargets: []))), "3 sections")
        XCTAssertEqual(detail(.fillet(body: body, edges: [], radius: Expr(value: 1))), "0 edges")
        XCTAssertEqual(detail(.shell(body: body, openFaces: [], thickness: Expr(value: 1), corner: nil)), "0 faces")
        XCTAssertEqual(detail(.deleteFace(body: body, faces: [])), "0 faces")
        XCTAssertEqual(detail(.scaleFace(face: face, factor: Expr(value: 2))), "1 face")
        XCTAssertEqual(detail(.boolean(kind: .union, target: body, tools: [body, body])), "3 bodies")
        XCTAssertEqual(detail(.boolean(kind: .subtract, target: body, tools: [body])), "1 tool")
        XCTAssertEqual(detail(.boolean(kind: .intersect, target: body, tools: [body, body])), "2 tools")
        XCTAssertEqual(detail(.mirror(body: body, plane: PlaneRef(source: .ground), keepOriginal: true)), "Bracket")
        let gone = BodyRef(producer: FeatureID(), bodyID: BodyID())
        XCTAssertEqual(detail(.transform(body: gone, delta: .identity)), "1 body")
        XCTAssertEqual(detail(.deleteBody(bodies: [body, gone])), "2 bodies")
        XCTAssertEqual(detail(.imprint(body: body, sketches: [sketchB])), "Top")
        XCTAssertEqual(detail(.imprint(body: body, sketches: [sketchA, sketchB])), "2 sketches")
        XCTAssertNil(detail(.primitive(spec: .box(width: 1, depth: 1, height: 1), placement: .identity)))
    }

    func testValueTextHasItsUnitAndIsNilWhenThereIsNone() {
        func value(_ kind: FeatureKind, _ unit: DisplayUnit = .millimeters) -> String? {
            EditorViewModel.historyValueText(kind, unit: unit)
        }
        XCTAssertEqual(value(extrude([profile(sketchA)], distance: 12.5)), "12.5 mm")
        XCTAssertEqual(value(extrude([profile(sketchA)], distance: 20), .centimeters), "2 cm")
        XCTAssertEqual(value(.fillet(body: body, edges: [], radius: Expr(value: 2))), "2 mm")
        XCTAssertEqual(value(.revolve(profile: profile(sketchA), plane: PlaneRef(source: .ground),
                                      axis: AxisRef(source: .explicit(RevolveAxis(point: .zero, direction: SIMD2(0, 1)))), angle: Expr(value: 90),
                                      boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                                      elevation: nil)), "90°")
        XCTAssertEqual(value(.pattern(body: body, spec: PatternSpec(kind: .linear, count: 4))), "×4")
        let grid = PatternSpec(kind: .linear, directions: [
            PatternDirection(axis: SIMD3(1, 0, 0), distance: 10, count: 3),
            PatternDirection(axis: SIMD3(0, 0, 1), distance: 10, count: 2)])
        XCTAssertEqual(value(.pattern(body: body, spec: grid)), "×6", "a grid counts every position")
        var row = EditorViewModel.FeatureRow(id: FeatureID(), name: "P", kindLabel: "", suppressed: false,
                                             hasError: false, errorText: nil)
        row.patternSpec = PatternSpec(kind: .linear, count: 4, spacing: 5)
        XCTAssertTrue(row.showsPatternFields, "an old-style row keeps its inline fields")
        row.patternSpec = grid
        XCTAssertFalse(row.showsPatternFields, "a step with directions opens in its tool instead")
        XCTAssertNil(value(.boolean(kind: .union, target: body, tools: [body])))
        XCTAssertNil(value(.transform(body: body, delta: .identity)))
        XCTAssertNil(value(.mirror(body: body, plane: PlaneRef(source: .ground), keepOriginal: false)))
        XCTAssertNil(value(.primitive(spec: .box(width: 1, depth: 1, height: 1), placement: .identity)))
    }

    func testIconIsTheToolButtons() {
        XCTAssertEqual(ToolGlyphs.glyph(for: extrude([profile(sketchA)])), .system("arrow.up.to.line"))
        XCTAssertEqual(ToolGlyphs.glyph(for: .offsetFace(body: body, faces: [], distance: Expr(value: 1))),
                       .offsetFace)
        XCTAssertEqual(ToolGlyphs.glyph(for: .blendRadius(body: body, faces: [], radius: Expr(value: 1))),
                       .offsetFace)
        XCTAssertEqual(ToolGlyphs.glyph(for: .boolean(kind: .subtract, target: body, tools: [])),
                       .system("minus.square"))
        XCTAssertEqual(ToolGlyphs.glyph(for: .boolean(kind: .intersect, target: body, tools: [])),
                       .system("square.on.square.intersection.dashed"))
        XCTAssertEqual(ToolGlyphs.glyph(for: .pushPull(face: face, distance: Expr(value: 1),
                                                       mode: .cylinderRadial)), .system("circle.dashed"))
        var scaled = Transform3D.identity
        scaled.scale = 2
        scaled.rotation = simd_quatd(angle: 0.5, axis: SIMD3(0, 1, 0))
        XCTAssertEqual(ToolGlyphs.glyph(for: .transform(body: body, delta: scaled)), .system(ToolGlyphs.scale))
        var turned = Transform3D.identity
        turned.rotation = simd_quatd(angle: 0.5, axis: SIMD3(0, 1, 0))
        turned.translation = SIMD3(1, 0, 0)
        XCTAssertEqual(ToolGlyphs.glyph(for: .transform(body: body, delta: turned)), .system(ToolGlyphs.rotate))
        XCTAssertEqual(ToolGlyphs.glyph(for: .transform(body: body, delta: Transform3D(translation: SIMD3(1, 0, 0)))),
                       .system(ToolGlyphs.move))
        XCTAssertEqual(ToolGlyphs.glyph(for: .deleteBody(bodies: [])), .system("trash"))
    }

    func testReopensInToolOnlyForKindsWithAnEditTool() {
        XCTAssertTrue(EditorViewModel.reopensInTool(.fillet(body: body, edges: [], radius: Expr(value: 1))))
        XCTAssertTrue(EditorViewModel.reopensInTool(.shell(body: body, openFaces: [], thickness: Expr(value: 1),
                                                            corner: nil)))
        XCTAssertTrue(EditorViewModel.reopensInTool(.deleteFace(body: body, faces: [])))
        XCTAssertTrue(EditorViewModel.reopensInTool(.boolean(kind: .union, target: body, tools: [])))
        XCTAssertTrue(EditorViewModel.reopensInTool(.loft(sections: [], boolean: BooleanIntent(op: .newBody,
                                                                                              resolvedTargets: []))))
        XCTAssertTrue(EditorViewModel.reopensInTool(extrude([profile(sketchA)])))
        XCTAssertTrue(EditorViewModel.reopensInTool(.pattern(body: body, spec: PatternSpec(kind: .linear, count: 2))))
        XCTAssertTrue(EditorViewModel.reopensInTool(.transform(body: body, delta: .identity)))
        XCTAssertTrue(EditorViewModel.reopensInTool(.mirror(body: body, plane: PlaneRef(source: .ground),
                                                            keepOriginal: true)))
        XCTAssertTrue(EditorViewModel.reopensInTool(.translate(design: TranslateDesign(
            bodies: [body], start: .zero, end: SIMD3(10, 0, 0), copy: false))))
        XCTAssertFalse(EditorViewModel.reopensInTool(.primitive(spec: .box(width: 1, depth: 1, height: 1),
                                                                placement: .identity)))
    }

    func testTranslateRowPresentation() {
        let gone = BodyRef(producer: FeatureID(), bodyID: BodyID())
        let singleMove = FeatureKind.translate(design: TranslateDesign(
            bodies: [body], start: .zero, end: SIMD3(15, 0, 0), copy: false))
        let singleUnnamed = FeatureKind.translate(design: TranslateDesign(
            bodies: [gone], start: SIMD3(1, 0, 0), end: SIMD3(1, 20, 0), copy: false))
        let multiCopy = FeatureKind.translate(design: TranslateDesign(
            bodies: [body, gone], start: .zero, end: SIMD3(0, 0, 25), copy: true))

        XCTAssertEqual(EditorViewModel.kindLabel(singleMove), "Translate")
        XCTAssertEqual(EditorViewModel.kindLabel(multiCopy), "Translate Copy")
        XCTAssertEqual(ToolGlyphs.glyph(for: singleMove), .system(ToolGlyphs.move))
        XCTAssertEqual(ToolGlyphs.glyph(for: multiCopy), .system(ToolGlyphs.move))

        XCTAssertEqual(detail(singleMove), "Bracket")
        XCTAssertEqual(detail(singleUnnamed), "1 body")
        XCTAssertEqual(detail(multiCopy), "2 bodies")

        XCTAssertEqual(EditorViewModel.historyValueText(singleMove, unit: .millimeters), "15 mm")
        XCTAssertEqual(EditorViewModel.historyValueText(singleUnnamed, unit: .centimeters), "2 cm")

        XCTAssertTrue(EditorViewModel.reopensInTool(singleMove))
        XCTAssertTrue(EditorViewModel.reopensInTool(multiCopy))
        XCTAssertTrue(EditorViewModel.toolRepicksReferences(singleMove))
        XCTAssertTrue(EditorViewModel.toolRepicksReferences(multiCopy))
    }

    // MARK: In the editor

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(
            for: schema, configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "History Rows")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    /// A feature-owned 10 mm box at `x`.
    private func ownedBox(_ vm: EditorViewModel, _ name: String, x: Double) -> (body: BodyID, node: FeatureID) {
        var document = vm.session.document
        var placement = Transform3D.identity
        placement.translation = SIMD3(x, 0, 0)
        let mesh = Mesh.primitive(.box(width: 10, depth: 10, height: 10)).transformed(by: placement.euclid)
        let body = Body(name: name, transform: .identity, euclidMesh: mesh, revision: document.nextRevision())
        let node = FeatureNode(name: name,
                               kind: .primitive(spec: .box(width: 10, depth: 10, height: 10), placement: placement),
                               outputBodyIDs: [body.id])
        vm.session.perform(CompositeCommand(title: name, commands: [
            AddBodyCommand(body: body), AppendFeatureCommand(node: node),
        ]))
        return (body.id, node.id)
    }

    /// Boxes A and B, a 1 mm fillet and a 1 mm shell of A, and B cut from A.
    private func steps(_ vm: EditorViewModel) async
        -> (a: (body: BodyID, node: FeatureID), fillet: FeatureID, shell: FeatureID, cut: FeatureID) {
        let a = ownedBox(vm, "A", x: 0)
        let b = ownedBox(vm, "B", x: 5)
        await vm.session.rebuildsSettled()
        let aRef = BodyRef(producer: a.node, bodyID: a.body)
        let fillet = FeatureNode(name: "Fillet", kind: .fillet(body: aRef, edges: [], radius: Expr(value: 1)),
                                 outputBodyIDs: [a.body])
        let shell = FeatureNode(name: "Shell", kind: .shell(body: BodyRef(producer: fillet.id, bodyID: a.body),
                                                            openFaces: [], thickness: Expr(value: 1), corner: nil),
                                outputBodyIDs: [a.body])
        let cut = FeatureNode(name: "Subtract", kind: .boolean(
            kind: .subtract, target: BodyRef(producer: shell.id, bodyID: a.body),
            tools: [BodyRef(producer: b.node, bodyID: b.body)]), outputBodyIDs: [a.body])
        vm.session.recordAndRebuild([fillet, shell, cut], title: "Steps")
        await vm.session.rebuildsSettled()
        return (a, fillet.id, shell.id, cut.id)
    }

    private func kindDescription(_ vm: EditorViewModel, _ id: FeatureID) -> String {
        String(describing: vm.session.document.features.node(id)?.kind)
    }

    func testTappingARowArmsItsEditAndAnotherRowClosesItUnchanged() async throws {
        let vm = try makeViewModel()
        let s = await steps(vm)
        let filletBefore = kindDescription(vm, s.fillet)
        let shellBefore = kindDescription(vm, s.shell)

        vm.selectHistoryRow(s.fillet)
        XCTAssertEqual(vm.historySelection, s.fillet)
        XCTAssertEqual(vm.blendEditingFeature, s.fillet)
        XCTAssertEqual(vm.mode, .pickingBlendEdges(.fillet))

        vm.selectHistoryRow(s.shell)
        XCTAssertEqual(vm.historySelection, s.shell)
        XCTAssertNil(vm.blendEditingFeature, "the fillet's edit does not leak into the shell's")
        XCTAssertEqual(vm.shellEditingFeature, s.shell)
        XCTAssertEqual(vm.mode, .pickingShellFaces)
        XCTAssertEqual(kindDescription(vm, s.fillet), filletBefore, "closed with nothing changed")

        vm.selectHistoryRow(s.cut)
        XCTAssertNil(vm.shellEditingFeature)
        XCTAssertEqual(vm.booleanEditingFeature, s.cut)
        XCTAssertEqual(vm.mode, .pickingBooleanTool(.subtract))
        XCTAssertEqual(kindDescription(vm, s.shell), shellBefore)

        // A plain step: its bodies are selected, the boolean edit closes.
        vm.selectHistoryRow(s.a.node)
        XCTAssertNil(vm.booleanEditingFeature)
        XCTAssertEqual(vm.historySelection, s.a.node)
        vm.cancelTool()
        vm.cancelTransientPicks()
    }

    func testASkippedOrRolledBackRowOnlySelects() async throws {
        let vm = try makeViewModel()
        let s = await steps(vm)
        vm.setFeatureSuppressed(s.fillet, true)
        await vm.session.rebuildsSettled()
        vm.selectHistoryRow(s.fillet)
        XCTAssertEqual(vm.historySelection, s.fillet)
        XCTAssertNil(vm.blendEditingFeature)
        XCTAssertNotEqual(vm.mode, .pickingBlendEdges(.fillet))

        vm.rollbackToFeature(s.fillet)
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.historySelection, s.fillet, "a history change keeps the row while its node exists")
        vm.selectHistoryRow(s.shell)
        XCTAssertEqual(vm.historySelection, s.shell)
        XCTAssertNil(vm.shellEditingFeature)
        XCTAssertNotEqual(vm.mode, .pickingShellFaces)
    }

    func testTheSelectionSurvivesAnEditAndGoesWithItsNode() async throws {
        let vm = try makeViewModel()
        let s = await steps(vm)
        vm.selectHistoryRow(s.fillet)
        vm.cancelBlend()
        XCTAssertEqual(vm.historySelection, s.fillet, "stays after the tool closes")

        vm.editFeatureScalar(s.fillet, key: .primary, value: 1.5)
        await vm.session.rebuildsSettled()
        XCTAssertEqual(vm.historySelection, s.fillet, "an edit keeps it")
        XCTAssertEqual(vm.historyRows.first { $0.id == s.fillet }?.valueText, "1.5 mm")

        vm.deleteFeature(s.fillet)
        await vm.session.rebuildsSettled()
        XCTAssertNil(vm.historySelection, "goes with its node")

        vm.selectHistoryRow(s.shell)
        vm.showHistoryPanel = true
        vm.showHistoryPanel = false
        XCTAssertNil(vm.historySelection, "closing the panel lets go")
    }

    func testRowsCarryTheirDetailValueAndIcon() async throws {
        let vm = try makeViewModel()
        let s = await steps(vm)
        let rows = vm.historyRows
        let fillet = try XCTUnwrap(rows.first { $0.id == s.fillet })
        XCTAssertEqual(fillet.detail, "0 edges")
        XCTAssertEqual(fillet.valueText, "1 mm")
        XCTAssertEqual(fillet.glyph, .system(ToolGlyphs.fillet))
        XCTAssertTrue(fillet.opensInTool)
        let box = try XCTUnwrap(rows.first { $0.id == s.a.node })
        XCTAssertNil(box.valueText)
        XCTAssertFalse(box.opensInTool)
    }

    func testASkippedRowKeepsItsFieldsAndARolledBackOneHidesThem() async throws {
        let vm = try makeViewModel()
        let s = await steps(vm)
        func row(_ id: FeatureID) throws -> EditorViewModel.FeatureRow {
            try XCTUnwrap(vm.historyRows.first { $0.id == id })
        }
        XCTAssertTrue(try row(s.fillet).opensInTool)

        vm.setFeatureSuppressed(s.fillet, true)
        await vm.session.rebuildsSettled()
        vm.selectHistoryRow(s.fillet)
        XCTAssertFalse(try row(s.fillet).opensInTool, "no tool opens: the row has its fields")
        XCTAssertFalse(try row(s.fillet).scalars.isEmpty)
        XCTAssertTrue(try row(s.fillet).showsFields)
        vm.editFeatureScalar(s.fillet, key: .primary, value: 2)
        await vm.session.rebuildsSettled()
        XCTAssertEqual(try row(s.fillet).valueText, "2 mm")

        vm.setFeatureSuppressed(s.fillet, false)
        await vm.session.rebuildsSettled()
        XCTAssertTrue(try row(s.fillet).opensInTool)
        vm.rollbackToFeature(s.fillet)
        await vm.session.rebuildsSettled()
        XCTAssertTrue(try row(s.fillet).opensInTool, "the last active step")
        XCTAssertFalse(try row(s.shell).opensInTool, "rolled back")
        XCTAssertFalse(try row(s.shell).showsFields, "past the bar an edit does nothing")
    }

    func testRollBackToACutAndToTheLatest() async throws {
        let vm = try makeViewModel()
        let session = vm.session
        for name in ["A", "B", "C"] {
            session.recordAndRebuild([FeatureNode(
                name: name,
                kind: .primitive(spec: .box(width: 1, depth: 1, height: 1), placement: .identity),
                outputBodyIDs: [BodyID()])], title: name, mode: .inline)
        }
        XCTAssertEqual(session.document.bodies.count, 3)

        var landed = false
        vm.rollBack(toCut: 1) { landed = true }
        await session.rebuildsSettled()
        XCTAssertTrue(landed)
        XCTAssertEqual(session.document.features.rollbackIndex, 1)
        XCTAssertEqual(session.document.bodies.count, 1)

        vm.rollBack(toCut: 0)
        await session.rebuildsSettled()
        XCTAssertEqual(session.document.features.rollbackIndex, 0)
        XCTAssertTrue(session.document.bodies.isEmpty)

        vm.rollBack(toCut: 3)
        await session.rebuildsSettled()
        XCTAssertNil(session.document.features.rollbackIndex, "past the last step is the latest")
        XCTAssertEqual(session.document.bodies.count, 3)
    }

    func testARowTappedWhileSketchingLeavesTheSketchProperly() async throws {
        let vm = try makeViewModel()
        let s = await steps(vm)
        for id in [s.fillet, s.shell, s.cut] {
            let sketches = vm.session.document.sketches.count
            vm.beginSketch(on: .offsetGround(z: 0), tool: .line)
            guard case .sketching = vm.mode else { return XCTFail("sketching") }
            XCTAssertEqual(vm.session.document.sketches.count, sketches + 1)
            vm.selectHistoryRow(id)
            XCTAssertFalse(vm.mode.isSketching)
            XCTAssertEqual(vm.session.document.sketches.count, sketches, "the empty sketch is gone")
            await vm.session.rebuildsSettled()
            vm.cancelTransientPicks()
            vm.cancelTool()
            vm.mode = .idle
        }
    }

    func testTheMenuOffersReferencesOnlyWhereATapDoesNot() async throws {
        let vm = try makeViewModel()
        let s = await steps(vm)
        func offers(_ id: FeatureID) throws -> Bool {
            try XCTUnwrap(vm.historyRows.first { $0.id == id }).menuEditsReferences
        }
        for id in [s.fillet, s.shell, s.cut] { XCTAssertFalse(try offers(id), "the tap picks them again") }
        XCTAssertFalse(EditorViewModel.toolRepicksReferences(extrude([profile(sketchA)])), "Edit Profile stays")

        vm.setFeatureSuppressed(s.fillet, true)
        await vm.session.rebuildsSettled()
        XCTAssertTrue(try offers(s.fillet), "a skipped step's tap opens nothing")
    }
}
