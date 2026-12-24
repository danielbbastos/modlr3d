import XCTest
@testable import modlr3d

/// The Union / Subtract / Intersect tool's rules as plain values: the sets,
/// the badge layout, the step it records and the history Type change.
final class BooleanToolStateTests: XCTestCase {
    private let a = BodyID(), b = BodyID(), c = BodyID()

    func testSelectionSplitsBySet() {
        let union = BooleanToolState(kind: .union, ordered: [a, b, c, a])
        XCTAssertEqual(union.primary, [a, b, c])
        XCTAssertEqual(union.secondary, [])
        let subtract = BooleanToolState(kind: .subtract, ordered: [b, a, c])
        XCTAssertEqual(subtract.primary, [b])
        XCTAssertEqual(subtract.secondary, [a, c])
        XCTAssertFalse(subtract.keepPrimary)
        XCTAssertFalse(subtract.keepSecondary)
        XCTAssertEqual(BooleanToolState(kind: .intersect, ordered: []).picked, [])
    }

    func testTapFillsPrimaryThenSecondaryAndTakesBack() {
        var state = BooleanToolState(kind: .subtract, ordered: [])
        state.tap(a)
        state.tap(b)
        state.tap(c)
        XCTAssertEqual(state.primary, [a])
        XCTAssertEqual(state.secondary, [b, c])
        state.tap(b)
        XCTAssertEqual(state.secondary, [c])
        state.tap(a)
        XCTAssertEqual(state.primary, [])
        // An empty primary set takes the next tap.
        state.tap(b)
        XCTAssertEqual(state.primary, [b])

        var union = BooleanToolState(kind: .union, ordered: [a])
        union.tap(b)
        XCTAssertEqual(union.primary, [a, b])
        XCTAssertEqual(union.secondary, [])
    }

    func testFlipMovesBetweenSetsAndUnionHasOne() {
        var state = BooleanToolState(kind: .intersect, ordered: [a, b])
        state.flip(b)
        XCTAssertEqual(state.primary, [a, b])
        XCTAssertEqual(state.secondary, [])
        state.flip(a)
        XCTAssertEqual(state.primary, [b])
        XCTAssertEqual(state.secondary, [a])
        var union = BooleanToolState(kind: .union, ordered: [a, b])
        union.flip(a)
        XCTAssertEqual(union.primary, [a, b])
    }

    func testTargetsAndToolsPerKind() {
        let a = BodyID(), b = BodyID(), c = BodyID()
        let union = BooleanToolState(kind: .union, primary: [a, b, c], keepPrimary: true)
        XCTAssertEqual(union.targets, [a])
        XCTAssertEqual(union.tools, [b, c])
        XCTAssertTrue(union.keepTargets && union.keepTools, "one toggle keeps them all")
        let subtract = BooleanToolState(kind: .subtract, primary: [a, b], secondary: [c], keepSecondary: true)
        XCTAssertEqual(subtract.targets, [a, b])
        XCTAssertEqual(subtract.tools, [c])
        XCTAssertFalse(subtract.keepTargets)
        XCTAssertTrue(subtract.keepTools)
    }

    func testRetypeKeepsTheBodiesAndToggles() {
        let a = BodyID(), b = BodyID(), c = BodyID()
        let subtract = BooleanToolState(kind: .subtract, primary: [a, b], secondary: [c], keepSecondary: true)
        var expected = subtract
        expected.kind = .intersect
        XCTAssertEqual(subtract.retyped(to: .intersect), expected, "the sets stay")
        XCTAssertEqual(subtract.retyped(to: .union).primary, [a, b, c])
        XCTAssertEqual(subtract.retyped(to: .union).secondary, [])

        let union = BooleanToolState(kind: .union, primary: [a, b, c], keepPrimary: true)
        let split = union.retyped(to: .subtract)
        XCTAssertEqual(split.primary, [a])
        XCTAssertEqual(split.secondary, [b, c])
        XCTAssertTrue(split.keepPrimary && split.keepSecondary)
        XCTAssertEqual(union.retyped(to: .union), union)
    }

    func testCanBuildAndPrune() {
        XCTAssertFalse(BooleanToolState(kind: .union, ordered: [a]).canBuild)
        XCTAssertTrue(BooleanToolState(kind: .union, ordered: [a, b]).canBuild)
        XCTAssertFalse(BooleanToolState(kind: .subtract, primary: [a, b]).canBuild)
        XCTAssertTrue(BooleanToolState(kind: .subtract, ordered: [a, b]).canBuild)
        var state = BooleanToolState(kind: .subtract, ordered: [a, b, c])
        state.remove(c)
        XCTAssertEqual(state.secondary, [b])
        let pruned = state.pruned(keeping: [a])
        XCTAssertEqual(pruned.primary, [a])
        XCTAssertEqual(pruned.secondary, [])
        XCTAssertFalse(pruned.canBuild)
    }

    func testBadgesNeverOverlap() {
        let anchors = [CGPoint(x: 100, y: 100), CGPoint(x: 104, y: 98), CGPoint(x: 100, y: 100),
                       CGPoint(x: 300, y: 50)]
        let placed = BooleanBadgeLayout.layout(anchors)
        XCTAssertEqual(placed.count, anchors.count)
        XCTAssertEqual(placed[0], anchors[0], "the first stays where its body is")
        XCTAssertEqual(placed[3], anchors[3], "one far from the rest stays too")
        for i in placed.indices {
            for j in placed.indices where j > i {
                let d = hypot(placed[i].x - placed[j].x, placed[i].y - placed[j].y)
                XCTAssertGreaterThanOrEqual(d, BooleanBadgeLayout.spacing - 1e-6, "\(i) and \(j)")
            }
        }
        XCTAssertGreaterThanOrEqual(BooleanBadgeLayout.spacing, BooleanBadgeLayout.diameter)
    }

    // MARK: The recorded step

    private lazy var owners: [BodyID: FeatureID] = [a: FeatureID(), b: FeatureID(), c: FeatureID()]

    @MainActor
    func testOneTargetConsumedWritesNoDesign() throws {
        let owners = self.owners
        for kind in [BooleanKind.union, .subtract] {
            let state = BooleanToolState(kind: kind, ordered: [a, b, c])
            let step = try XCTUnwrap(EditorViewModel.booleanStep(state, producer: { owners[$0] },
                                                                 copyID: { _ in BodyID() }))
            guard case let .boolean(recorded, target, tools, design) = step.kind else { return XCTFail() }
            XCTAssertEqual(recorded, kind)
            XCTAssertEqual(target.bodyID, a)
            XCTAssertEqual(tools.map(\.bodyID), [b, c])
            XCTAssertNil(design, "\(kind) reads like an old step")
            XCTAssertEqual(step.outputs, [a])
        }
        // Intersect with two tools needs the design: they are taken together.
        let intersect = BooleanToolState(kind: .intersect, ordered: [a, b, c])
        let step = try XCTUnwrap(EditorViewModel.booleanStep(intersect, producer: { owners[$0] },
                                                             copyID: { _ in BodyID() }))
        guard case let .boolean(_, _, _, design) = step.kind else { return XCTFail() }
        XCTAssertNotNil(design)
        let single = BooleanToolState(kind: .intersect, ordered: [a, b])
        guard case let .boolean(_, _, _, none)? = EditorViewModel.booleanStep(
            single, producer: { owners[$0] }, copyID: { _ in BodyID() })?.kind else { return XCTFail() }
        XCTAssertNil(none)
    }

    @MainActor
    func testKeptTargetsGetCopyIDsAndExtraTargetsRide() throws {
        let owners = self.owners
        let copyA = BodyID(), copyB = BodyID()
        var state = BooleanToolState(kind: .subtract, primary: [a, b], secondary: [c])
        state.keepPrimary = true
        let step = try XCTUnwrap(EditorViewModel.booleanStep(
            state, producer: { owners[$0] }, copyID: { $0 == self.a ? copyA : copyB }))
        guard case let .boolean(_, target, tools, design?) = step.kind else { return XCTFail() }
        XCTAssertEqual(target.bodyID, a)
        XCTAssertEqual(design.extraTargets.map(\.bodyID), [b])
        XCTAssertEqual(tools.map(\.bodyID), [c])
        XCTAssertTrue(design.keepTargets)
        XCTAssertFalse(design.keepTools)
        XCTAssertEqual(step.outputs, [copyA, copyB])
        // A body no feature made: no step.
        XCTAssertNil(EditorViewModel.booleanStep(state, producer: { $0 == self.c ? nil : owners[$0] },
                                                 copyID: { _ in BodyID() }))
    }

    func testRetypeKeepsAValidDesign() throws {
        let ref = { (id: BodyID) in BodyRef(producer: FeatureID(), bodyID: id) }
        // Two tools turned Intersect: taken together, so a design.
        let plain = FeatureKind.boolean(kind: .subtract, target: ref(a), tools: [ref(b), ref(c)])
        let toIntersect = try XCTUnwrap(EditorViewModel.retypedBooleanStep(plain, to: .intersect, outputs: [a]))
        guard case let .boolean(.intersect, _, _, design) = toIntersect.kind else { return XCTFail() }
        XCTAssertNotNil(design)
        XCTAssertEqual(toIntersect.outputs, [a])
        let back = try XCTUnwrap(EditorViewModel.retypedBooleanStep(toIntersect.kind, to: .subtract, outputs: [a]))
        guard case let .boolean(.subtract, _, _, none) = back.kind else { return XCTFail() }
        XCTAssertNil(none, "nothing left for a design to say")

        // Union keeping its originals turned Subtract: its tools stay too, and
        // each target gets its own copy id.
        let copy = BodyID()
        let union = FeatureKind.boolean(kind: .union, target: ref(a), tools: [ref(c)],
                                        design: BooleanDesign(extraTargets: [ref(b)], keepTargets: true))
        let retyped = try XCTUnwrap(EditorViewModel.retypedBooleanStep(union, to: .subtract, outputs: [copy]))
        guard case let .boolean(_, _, _, kept?) = retyped.kind else { return XCTFail() }
        XCTAssertTrue(kept.keepTools)
        XCTAssertEqual(retyped.outputs.count, 2)
        XCTAssertEqual(retyped.outputs.first, copy)
        let again = try XCTUnwrap(EditorViewModel.retypedBooleanStep(retyped.kind, to: .union, outputs: retyped.outputs))
        XCTAssertEqual(again.outputs, [copy])
    }
}
