import XCTest
import SwiftData
@testable import modlr3d

/// G8, first slice: every scalar a feature has is an editable field in its
/// History row — not only extrude's distance and the pattern trio. The row
/// model carries the scalars (label, unit, value); an edit by key rewrites
/// the node's `Expr` and rebuilds.
@MainActor
final class HistoryScalarEditTests: XCTestCase {
    nonisolated(unsafe) static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "History Scalar Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    // Dummy references: the nodes never need to evaluate cleanly (a broken
    // ref badges the row); the edit rewrites the KIND, which is what is pinned.
    private let profile = ProfileRef(sketchID: SketchID(), entityIDs: [UUID()], holeEntityIDs: [], seedPoint: nil)
    private let plane = PlaneRef(source: .ground)
    private let body = BodyRef(producer: FeatureID(), bodyID: BodyID())
    private let intent = BooleanIntent(op: .newBody, resolvedTargets: [])

    @discardableResult
    private func append(_ vm: EditorViewModel, _ name: String, _ kind: FeatureKind) -> FeatureID {
        let node = FeatureNode(name: name, kind: kind, outputBodyIDs: [])
        vm.session.perform(AppendFeatureCommand(node: node))
        return node.id
    }

    private func scalars(_ vm: EditorViewModel, _ id: FeatureID) -> [EditorViewModel.FeatureScalar] {
        vm.historyRows.first { $0.id == id }?.scalars ?? []
    }

    private func kind(_ vm: EditorViewModel, _ id: FeatureID) -> FeatureKind? {
        vm.session.document.features.node(id)?.kind
    }

    func testEveryScalarKindShowsLabelledUnitFields() throws {
        let vm = try makeViewModel()
        let extrude = append(vm, "E", .extrude(profile: profile, plane: plane, distance: Expr(value: 20),
                                               symmetric: false, boolean: intent, extraProfiles: []))
        let draft = append(vm, "D", .draftExtrude(profile: profile, plane: plane, distance: Expr(value: 30),
                                                  taperAngle: Expr(value: 5), symmetric: false, boolean: intent))
        let revolve = append(vm, "R", .revolve(profile: profile, plane: plane,
                                               axis: AxisRef(source: .sketchLine(SketchID(), UUID())),
                                               angle: Expr(value: 270), boolean: intent, elevation: nil))
        let chamfer = append(vm, "C", .chamfer(body: body, edges: [], setback: Expr(value: 1.5)))
        let fillet = append(vm, "F", .fillet(body: body, edges: [], radius: Expr(value: 2.5)))
        let shell = append(vm, "S", .shell(body: body, openFaces: [], thickness: Expr(value: 1.2), corner: nil))
        let mirror = append(vm, "M", .mirror(body: body, plane: plane, keepOriginal: true))

        func one(_ id: FeatureID, _ label: String, _ unit: String, _ value: Double,
                 file: StaticString = #filePath, line: UInt = #line) {
            let s = scalars(vm, id)
            XCTAssertEqual(s.count, 1, file: file, line: line)
            XCTAssertEqual(s.first?.key, .primary, file: file, line: line)
            XCTAssertEqual(s.first?.label, label, file: file, line: line)
            XCTAssertEqual(s.first?.unit, unit, file: file, line: line)
            XCTAssertEqual(s.first?.value ?? .nan, value, accuracy: 1e-12, file: file, line: line)
        }
        one(extrude, "Distance", "mm", 20)
        one(chamfer, "Setback", "mm", 1.5)
        one(fillet, "Radius", "mm", 2.5)
        one(shell, "Thickness", "mm", 1.2)
        XCTAssertEqual(scalars(vm, mirror), [], "a mirror has no scalar")

        let d = scalars(vm, draft)
        XCTAssertEqual(d.map(\.key), [.primary, .taperAngle])
        XCTAssertEqual(d.map(\.label), ["Distance", "Draft"])
        XCTAssertEqual(d.map(\.unit), ["mm", "°"])
        XCTAssertEqual(d.map(\.value), [30, 5])

        // A revolve shows its angle and its elevation (0 when it has none).
        let r = scalars(vm, revolve)
        XCTAssertEqual(r.map(\.key), [.primary, .elevation])
        XCTAssertEqual(r.map(\.label), ["Angle", "Elevation"])
        XCTAssertEqual(r.map(\.unit), ["°", "mm"])
        XCTAssertEqual(r.map(\.value), [270, 0])
    }

    // MARK: Revolve angle and elevation rules (pure)

    private func revolveKind(angle: Expr, elevation: Expr?) -> FeatureKind {
        .revolve(profile: profile, plane: plane,
                 axis: AxisRef(source: .explicit(RevolveAxis(point: .zero, direction: SIMD2(0, 1)))),
                 angle: angle, boolean: intent, elevation: elevation)
    }

    private func parts(_ kind: FeatureKind?) -> (angle: Expr, elevation: Expr?)? {
        guard case let .revolve(_, _, _, angle, _, elevation)? = kind else { return nil }
        return (angle, elevation)
    }

    func testFlatRevolveAngleEditsClampToOneTurn() throws {
        let flat = revolveKind(angle: Expr(value: 90), elevation: nil)
        let up = try XCTUnwrap(parts(EditorViewModel.revolveKind(flat, editing: .primary, to: Expr(value: 720))))
        XCTAssertEqual(up.angle, Expr(value: 360))
        XCTAssertNil(up.elevation)
        let down = try XCTUnwrap(parts(EditorViewModel.revolveKind(flat, editing: .primary, to: Expr(value: -500))))
        XCTAssertEqual(down.angle, Expr(value: -360))
        // A formula that evaluates past a turn becomes a plain value.
        let formula = try XCTUnwrap(parts(EditorViewModel.revolveKind(
            flat, editing: .primary, to: Expr(value: 400, formula: "a*2"))))
        XCTAssertEqual(formula.angle, Expr(value: 360))
        // In range, the formula is kept.
        let kept = try XCTUnwrap(parts(EditorViewModel.revolveKind(
            flat, editing: .primary, to: Expr(value: 200, formula: "a"))))
        XCTAssertEqual(kept.angle, Expr(value: 200, formula: "a"))
        // An elevation of value 0 is flat too.
        let zero = revolveKind(angle: Expr(value: 90), elevation: Expr(value: 0))
        XCTAssertEqual(parts(EditorViewModel.revolveKind(zero, editing: .primary, to: Expr(value: 1000)))?.angle,
                       Expr(value: 360))
        // The primary-scalar path (typed value) follows the same rule.
        XCTAssertEqual(parts(EditorViewModel.kind(flat, replacingScalar: 999))?.angle, Expr(value: 360))
    }

    func testElevatedRevolveAngleEditsPassThrough() throws {
        let coil = revolveKind(angle: Expr(value: 720), elevation: Expr(value: 40))
        let edited = try XCTUnwrap(parts(EditorViewModel.revolveKind(coil, editing: .primary, to: Expr(value: 1800))))
        XCTAssertEqual(edited.angle, Expr(value: 1800))
        XCTAssertEqual(edited.elevation, Expr(value: 40))
    }

    func testElevationZeroStoresNilAndClampsTheAngle() throws {
        let coil = revolveKind(angle: Expr(value: -720), elevation: Expr(value: 40))
        let flat = try XCTUnwrap(parts(EditorViewModel.revolveKind(coil, editing: .elevation, to: Expr(value: 0))))
        XCTAssertNil(flat.elevation)
        XCTAssertEqual(flat.angle, Expr(value: -360))
        // An in-range formula angle keeps its formula.
        let formulaCoil = revolveKind(angle: Expr(value: 180, formula: "a"), elevation: Expr(value: 5))
        let kept = try XCTUnwrap(parts(EditorViewModel.revolveKind(formulaCoil, editing: .elevation,
                                                                   to: Expr(value: 0))))
        XCTAssertEqual(kept.angle, Expr(value: 180, formula: "a"))
        XCTAssertNil(kept.elevation)
        // Raising a flat revolve's elevation leaves the angle alone.
        let flatOne = revolveKind(angle: Expr(value: 90), elevation: nil)
        let raised = try XCTUnwrap(parts(EditorViewModel.revolveKind(flatOne, editing: .elevation,
                                                                     to: Expr(value: -12))))
        XCTAssertEqual(raised.elevation, Expr(value: -12))
        XCTAssertEqual(raised.angle, Expr(value: 90))
    }

    func testRevolveEditsThatChangeNothingAreNoOps() {
        let flat = revolveKind(angle: Expr(value: 360), elevation: nil)
        XCTAssertNil(EditorViewModel.revolveKind(flat, editing: .elevation, to: Expr(value: 0)))
        XCTAssertNil(EditorViewModel.revolveKind(flat, editing: .primary, to: Expr(value: 360)))
        XCTAssertNil(EditorViewModel.revolveKind(flat, editing: .primary, to: Expr(value: 720)),
                     "clamps back to the same full turn")
        XCTAssertNil(EditorViewModel.revolveKind(flat, editing: .taperAngle, to: Expr(value: 3)))
        let coil = revolveKind(angle: Expr(value: 720), elevation: Expr(value: 40))
        XCTAssertNil(EditorViewModel.revolveKind(coil, editing: .elevation, to: Expr(value: 40)))
        XCTAssertNil(EditorViewModel.revolveKind(.fillet(body: body, edges: [], radius: Expr(value: 1)),
                                                 editing: .primary, to: Expr(value: 2)))
    }

    func testRevolveRowLabelShowsTheElevation() {
        XCTAssertEqual(EditorViewModel.kindLabel(revolveKind(angle: Expr(value: 720), elevation: Expr(value: 40))),
                       "Revolve 720°, 40 mm")
        XCTAssertEqual(EditorViewModel.kindLabel(revolveKind(angle: Expr(value: 90), elevation: nil)),
                       "Revolve 90°")
        XCTAssertEqual(EditorViewModel.kindLabel(revolveKind(angle: Expr(value: 90), elevation: Expr(value: 0))),
                       "Revolve 90°")
    }

    func testEditingByKeyRewritesTheNodeAndTheRowFollows() async throws {
        let vm = try makeViewModel()
        let draft = append(vm, "D", .draftExtrude(profile: profile, plane: plane, distance: Expr(value: 30),
                                                  taperAngle: Expr(value: 5), symmetric: true, boolean: intent))
        await vm.session.rebuildsSettled()
        let revolve = append(vm, "R", .revolve(profile: profile, plane: plane,
                                               axis: AxisRef(source: .sketchLine(SketchID(), UUID())),
                                               angle: Expr(value: 270), boolean: intent, elevation: nil))
        await vm.session.rebuildsSettled()
        let fillet = append(vm, "F", .fillet(body: body, edges: [], radius: Expr(value: 2.5)))
        await vm.session.rebuildsSettled()
        let shell = append(vm, "S", .shell(body: body, openFaces: [], thickness: Expr(value: 1.2), corner: nil))
        await vm.session.rebuildsSettled()

        vm.editFeatureScalar(draft, key: .taperAngle, value: 12)
        await vm.session.rebuildsSettled()
        vm.editFeatureScalar(draft, key: .primary, value: 45)
        await vm.session.rebuildsSettled()
        guard case let .draftExtrude(_, _, distance, taper, symmetric, _)? = kind(vm, draft) else {
            return XCTFail("draft extrude kind kept")
        }
        XCTAssertEqual(distance.value, 45)
        XCTAssertEqual(taper.value, 12)
        XCTAssertTrue(symmetric, "the other options ride along untouched")
        XCTAssertEqual(scalars(vm, draft).map(\.value), [45, 12])

        vm.editFeatureScalar(revolve, key: .primary, value: 90)
        await vm.session.rebuildsSettled()
        guard case let .revolve(_, _, _, angle, _, _)? = kind(vm, revolve) else { return XCTFail("revolve kept") }
        XCTAssertEqual(angle.value, 90)

        // Elevation by key: one undo step, the row follows.
        let undoBefore = vm.session.undoStack.undoCommands.count
        vm.editFeatureScalar(revolve, key: .elevation, value: 30)
        await vm.session.rebuildsSettled()
        guard case let .revolve(_, _, _, _, _, elevation)? = kind(vm, revolve) else { return XCTFail("revolve kept") }
        XCTAssertEqual(elevation, Expr(value: 30))
        XCTAssertEqual(scalars(vm, revolve).map(\.value), [90, 30])
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoBefore + 1)

        vm.editFeatureScalar(fillet, key: .primary, value: 4)
        await vm.session.rebuildsSettled()
        guard case let .fillet(_, _, radius)? = kind(vm, fillet) else { return XCTFail("fillet kept") }
        XCTAssertEqual(radius.value, 4)

        vm.editFeatureScalar(shell, key: .primary, value: 0.8)
        await vm.session.rebuildsSettled()
        guard case let .shell(_, _, thickness, _)? = kind(vm, shell) else { return XCTFail("shell kept") }
        XCTAssertEqual(thickness.value, 0.8)

        // A key the kind does not have is ignored.
        vm.editFeatureScalar(fillet, key: .taperAngle, value: 99)
        await vm.session.rebuildsSettled()
        guard case let .fillet(_, _, radius2)? = kind(vm, fillet) else { return XCTFail("fillet kept") }
        XCTAssertEqual(radius2.value, 4)
    }

    func testAScalarEditIsOneUndoStep() async throws {
        let vm = try makeViewModel()
        let shell = append(vm, "S", .shell(body: body, openFaces: [], thickness: Expr(value: 1.2), corner: nil))
        await vm.session.rebuildsSettled()
        vm.editFeatureScalar(shell, key: .primary, value: 3)
        await vm.session.rebuildsSettled()
        guard case let .shell(_, _, t1, _)? = kind(vm, shell) else { return XCTFail("shell kept") }
        XCTAssertEqual(t1.value, 3)
        vm.session.undo()
        await vm.session.rebuildsSettled()
        guard case let .shell(_, _, t0, _)? = kind(vm, shell) else { return XCTFail("shell kept") }
        XCTAssertEqual(t0.value, 1.2, "undo restores the previous thickness")
        vm.session.redo()
        await vm.session.rebuildsSettled()
        guard case let .shell(_, _, t2, _)? = kind(vm, shell) else { return XCTFail("shell kept") }
        XCTAssertEqual(t2.value, 3)
    }
}
