//
//  BooleanDesignTests.swift
//  modlr3dTests
//
//  Boolean steps of several bodies (`BooleanDesign`) as pure values: the
//  replay, the live tool's `BooleanBuild`, and `CombineBodiesCommand`.
//  Every body is a 10 mm tall, 10 mm deep box, so a volume is 100 × its
//  x extent.
//

import XCTest
import simd
@testable import modlr3d

@MainActor
final class BooleanDesignTests: XCTestCase {

    private struct Box {
        let node = FeatureID()
        let body = BodyID()
        var ref: BodyRef { BodyRef(producer: node, bodyID: body) }
    }

    /// A box spanning x `from…to`.
    private func boxNode(_ box: Box, from: Double, to: Double) -> FeatureNode {
        var placement = Transform3D.identity
        placement.translation = SIMD3((from + to) / 2, 0, 0)
        return FeatureNode(id: box.node, name: "Box",
                           kind: .primitive(spec: .box(width: to - from, depth: 10, height: 10),
                                            placement: placement),
                           outputBodyIDs: [box.body])
    }

    private func booleanNode(_ kind: BooleanKind, targets: [Box], tools: [Box],
                             keepTargets: Bool = false, keepTools: Bool = false,
                             outputs: [BodyID]? = nil) -> FeatureNode {
        let design = BooleanDesign(extraTargets: targets.dropFirst().map(\.ref),
                                   keepTargets: keepTargets, keepTools: keepTools)
        return FeatureNode(name: "Combine", kind: .boolean(
            kind: kind, target: targets[0].ref, tools: tools.map(\.ref), design: design),
            outputBodyIDs: outputs ?? (keepTargets ? targets.map { _ in BodyID() } : []))
    }

    private func evaluate(_ nodes: [FeatureNode]) -> EvalResult {
        var revision: UInt64 = 0
        return FeatureGraph(nodes: nodes).evaluate(
            sketches: [], planes: [], naming: SignatureNaming(),
            nextRevision: { revision += 1; return revision })
    }

    private func volume(_ result: EvalResult, _ id: BodyID) -> Double? {
        result.bodies.first { $0.id == id }.map { MeasureKit.volume(of: $0) }
    }

    private func ids(_ result: EvalResult) -> Set<BodyID> { Set(result.bodies.map(\.id)) }

    // MARK: Payloads

    func testAnOldPayloadWithoutADesignDecodes() throws {
        let a = Box(), b = Box()
        let old = FeatureKind.boolean(kind: .subtract, target: a.ref, tools: [b.ref])
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("design"))
        guard case let .boolean(kind, target, tools, design) = try JSONDecoder().decode(FeatureKind.self, from: data) else {
            return XCTFail("boolean")
        }
        XCTAssertEqual(kind, .subtract)
        XCTAssertEqual(target, a.ref)
        XCTAssertEqual(tools, [b.ref])
        XCTAssertNil(design)
    }

    func testADesignRoundTrips() throws {
        let a = Box(), b = Box(), c = Box()
        let design = BooleanDesign(extraTargets: [c.ref], keepTargets: true, keepTools: true)
        let data = try JSONEncoder().encode(FeatureKind.boolean(kind: .intersect, target: a.ref, tools: [b.ref], design: design))
        guard case let .boolean(_, _, _, decoded) = try JSONDecoder().decode(FeatureKind.self, from: data) else {
            return XCTFail("boolean")
        }
        XCTAssertEqual(decoded, design)
    }

    func testExtraTargetsAreRead() {
        let a = Box(), b = Box(), c = Box()
        let node = booleanNode(.subtract, targets: [a, c], tools: [b])
        XCTAssertEqual(Set(node.consumedBodyIDs), [a.body, b.body, c.body])
    }

    // MARK: Union

    func testUnionJoinsEveryBodyIntoTheFirstTarget() throws {
        let a = Box(), b = Box(), c = Box()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(b, from: 0, to: 10), boxNode(c, from: 8, to: 18),
            booleanNode(.union, targets: [a, b], tools: [c]),
        ])
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(ids(result), [a.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, a.body)), 2300, accuracy: 0.5)
    }

    func testUnionKeepingTargetsMakesANewBody() throws {
        let a = Box(), b = Box(), c = Box()
        let copy = BodyID()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(b, from: 0, to: 10), boxNode(c, from: 8, to: 18),
            booleanNode(.union, targets: [a, b], tools: [c], keepTargets: true, outputs: [copy]),
        ])
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(ids(result), [a.body, b.body, c.body, copy])
        XCTAssertEqual(try XCTUnwrap(volume(result, copy)), 2300, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(volume(result, a.body)), 1000, accuracy: 0.5)
        XCTAssertEqual(result.bodies.last?.id, copy)
    }

    // MARK: Subtract

    func testSubtractCutsEveryTargetAndConsumesTheTools() throws {
        let a = Box(), c = Box(), t = Box()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 3, to: 17),
            booleanNode(.subtract, targets: [a, c], tools: [t]),
        ])
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(result.bodies.map(\.id), [a.body, c.body], "in place, in order")
        XCTAssertEqual(try XCTUnwrap(volume(result, a.body)), 800, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(volume(result, c.body)), 800, accuracy: 0.5)
    }

    func testSubtractKeepingBothMakesCopiesInTargetOrder() throws {
        let a = Box(), c = Box(), t = Box()
        let x = BodyID(), y = BodyID()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 3, to: 17),
            booleanNode(.subtract, targets: [a, c], tools: [t], keepTargets: true, keepTools: true,
                        outputs: [x, y]),
        ])
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(result.bodies.map(\.id), [a.body, c.body, t.body, x, y])
        XCTAssertEqual(try XCTUnwrap(volume(result, a.body)), 1000, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(volume(result, x)), 800, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(volume(result, y)), 800, accuracy: 0.5)
    }

    func testSubtractKeepingToolsOnly() throws {
        let a = Box(), c = Box(), t = Box()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 3, to: 17),
            booleanNode(.subtract, targets: [a, c], tools: [t], keepTools: true),
        ])
        XCTAssertEqual(ids(result), [a.body, c.body, t.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, t.body)), 1400, accuracy: 0.5)
    }

    func testSubtractRemovingAWholeTargetDropsIt() throws {
        let a = Box(), c = Box(), t = Box()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 3, to: 30),
            booleanNode(.subtract, targets: [a, c], tools: [t]),
        ])
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(ids(result), [a.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, a.body)), 800, accuracy: 0.5)
    }

    // MARK: Intersect

    func testIntersectKeepsWhatEachTargetSharesWithAllTools() throws {
        let a = Box(), c = Box(), t1 = Box(), t2 = Box()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25),
            boxNode(t1, from: 2, to: 8), boxNode(t2, from: 19, to: 21),
            booleanNode(.intersect, targets: [a, c], tools: [t1, t2]),
        ])
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(result.bodies.map(\.id), [a.body, c.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, a.body)), 300, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(volume(result, c.body)), 200, accuracy: 0.5)
    }

    func testIntersectDropsATargetWithNothingInCommon() throws {
        let a = Box(), c = Box(), t = Box()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 2, to: 8),
            booleanNode(.intersect, targets: [a, c], tools: [t]),
        ])
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(ids(result), [a.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, a.body)), 300, accuracy: 0.5)
    }

    func testIntersectKeepingTargetsLeavesTheEmptyOneAlone() throws {
        let a = Box(), c = Box(), t = Box()
        let x = BodyID(), y = BodyID()
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 2, to: 8),
            booleanNode(.intersect, targets: [a, c], tools: [t], keepTargets: true, outputs: [x, y]),
        ])
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(ids(result), [a.body, c.body, x])
        XCTAssertEqual(try XCTUnwrap(volume(result, x)), 300, accuracy: 0.5)
    }

    // MARK: Errors leave everything as it was

    private func assertUntouched(_ result: EvalResult, _ boxes: [Box], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.bodies.map(\.id), boxes.map(\.body), file: file, line: line)
    }

    func testAllEmptyIsAnErrorAndChangesNothing() {
        let a = Box(), c = Box(), t = Box()
        let node = booleanNode(.intersect, targets: [a, c], tools: [t])
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 40, to: 50), node,
        ])
        XCTAssertNotNil(result.errors[node.id])
        assertUntouched(result, [a, c, t])
    }

    func testTooFewOutputIDsIsABrokenRefAndChangesNothing() {
        let a = Box(), c = Box(), t = Box()
        let node = booleanNode(.subtract, targets: [a, c], tools: [t], keepTargets: true, outputs: [BodyID()])
        let result = evaluate([
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 3, to: 17), node,
        ])
        guard case .brokenRef? = result.errors[node.id] else { return XCTFail("\(result.errors)") }
        assertUntouched(result, [a, c, t])
    }

    func testABodyReadTwiceIsAnError() {
        let a = Box(), t = Box()
        let node = booleanNode(.subtract, targets: [a, t], tools: [t])
        let result = evaluate([boxNode(a, from: -5, to: 5), boxNode(t, from: 3, to: 17), node])
        guard case .brokenRef? = result.errors[node.id] else { return XCTFail("\(result.errors)") }
        assertUntouched(result, [a, t])
    }

    func testAMissingExtraTargetChangesNothing() {
        let a = Box(), c = Box(), t = Box()
        let node = booleanNode(.subtract, targets: [a, c], tools: [t])
        let result = evaluate([boxNode(a, from: -5, to: 5), boxNode(t, from: 3, to: 17), node])
        guard case .brokenRef? = result.errors[node.id] else { return XCTFail("\(result.errors)") }
        assertUntouched(result, [a, t])
    }

    // MARK: Rebuild

    func testEditingAnUpstreamExtraTargetRebuildsTheStep() throws {
        let a = Box(), c = Box(), t = Box()
        let boolean = booleanNode(.subtract, targets: [a, c], tools: [t])
        var cache = EvalCache()
        var revision: UInt64 = 0
        func run(_ cTo: Double) -> EvalResult {
            FeatureGraph(nodes: [
                boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: cTo), boxNode(t, from: 3, to: 17), boolean,
            ]).evaluate(sketches: [], planes: [], naming: SignatureNaming(),
                        nextRevision: { revision += 1; return revision }, cache: &cache)
        }
        XCTAssertEqual(try XCTUnwrap(volume(run(25), c.body)), 800, accuracy: 0.5)
        let edited = run(30)
        XCTAssertTrue(edited.errors.isEmpty, "\(edited.errors)")
        XCTAssertEqual(try XCTUnwrap(volume(edited, c.body)), 1300, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(volume(edited, a.body)), 800, accuracy: 0.5)
    }

    func testKeptBodiesSurviveARebuildPlan() {
        let a = Box(), c = Box(), t = Box()
        let x = BodyID(), y = BodyID()
        let graph = FeatureGraph(nodes: [
            boxNode(a, from: -5, to: 5), boxNode(c, from: 15, to: 25), boxNode(t, from: 3, to: 17),
            booleanNode(.subtract, targets: [a, c], tools: [t], keepTargets: true, keepTools: true, outputs: [x, y]),
        ])
        var doc = DesignDocument()
        var cache = EvalCache()
        for _ in 0..<2 {
            let plan = RebuildPlanner.plan(
                editedGraph: graph, previousGraph: doc.features, document: doc,
                sketches: [], planes: [], naming: SignatureNaming(), cache: &cache,
                nextRevision: { doc.nextRevision() }, leadingCommands: [], title: "Rebuild")
            for command in plan.commands { command.apply(to: &doc) }
            doc.features = graph
        }
        XCTAssertEqual(doc.bodies.map(\.id), [a.body, c.body, t.body, x, y])
    }

    // MARK: Live tool

    private func liveBodies(_ boxes: [(Box, Double, Double)]) -> [BodyID: Body] {
        let result = evaluate(boxes.map { boxNode($0.0, from: $0.1, to: $0.2) })
        return Dictionary(uniqueKeysWithValues: result.bodies.map { ($0.id, $0) })
    }

    func testBooleanBuildAgreesWithTheReplay() throws {
        let a = Box(), c = Box(), t1 = Box(), t2 = Box()
        let spans: [(Box, Double, Double)] = [(a, -5, 5), (c, 15, 25), (t1, 2, 8), (t2, 19, 21)]
        let bodies = liveBodies(spans)
        let replay = evaluate(spans.map { boxNode($0.0, from: $0.1, to: $0.2) }
                              + [booleanNode(.intersect, targets: [a, c], tools: [t1, t2])])
        let outcome = BooleanBuild.run(.init(
            kind: .intersect, targets: [bodies[a.body]!, bodies[c.body]!],
            tools: [bodies[t1.body]!, bodies[t2.body]!],
            keepTargets: false, copyIDs: []), isCancelled: { false })
        guard case let .bodies(results, usedMesh) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertFalse(usedMesh)
        XCTAssertEqual(results.map(\.id), [a.body, c.body])
        for body in results {
            XCTAssertEqual(MeasureKit.volume(of: body), try XCTUnwrap(volume(replay, body.id)), accuracy: 0.01)
            XCTAssertEqual(body.transform, .identity)
            XCTAssertNil(body.primitive)
        }
    }

    func testBooleanBuildUnionTakesTheCopyID() throws {
        let a = Box(), b = Box()
        let bodies = liveBodies([(a, -5, 5), (b, 0, 10)])
        let copy = BodyID()
        let outcome = BooleanBuild.run(.init(
            kind: .union, targets: [bodies[a.body]!, bodies[b.body]!], tools: [],
            keepTargets: true, copyIDs: [copy]), isCancelled: { false })
        guard case let .bodies(results, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(results.map(\.id), [copy])
        XCTAssertEqual(MeasureKit.volume(of: results[0]), 1500, accuracy: 0.5)
    }

    func testBooleanBuildReportsEmptyAndCancelled() {
        let a = Box(), t = Box()
        let bodies = liveBodies([(a, -5, 5), (t, 40, 50)])
        let request = BooleanBuild.Request(
            kind: .intersect, targets: [bodies[a.body]!], tools: [bodies[t.body]!],
            keepTargets: false, copyIDs: [])
        guard case .empty = BooleanBuild.run(request, isCancelled: { false }) else { return XCTFail("empty") }
        guard case .cancelled = BooleanBuild.run(request, isCancelled: { true }) else { return XCTFail("cancelled") }
    }

    // MARK: Command

    func testCombineCommandAppliesAndRevertsInOneStep() throws {
        let a = Box(), b = Box(), c = Box(), t = Box()
        let bodies = liveBodies([(a, -5, 5), (b, 40, 50), (c, 15, 25), (t, 3, 17)])
        var doc = DesignDocument()
        for id in [a.body, b.body, c.body, t.body] { doc.bodies.append(bodies[id]!) }
        for (index, name) in ["Body 1", "Body 2", "Lid", "Cutter"].enumerated() { doc.bodies[index].name = name }
        let before = doc.bodies
        guard case let .bodies(results, _) = BooleanBuild.run(.init(
            kind: .subtract, targets: [bodies[a.body]!, bodies[c.body]!], tools: [bodies[t.body]!],
            keepTargets: false, copyIDs: []), isCancelled: { false }) else {
            return XCTFail("built")
        }
        // Only A keeps a result here, so C is removed with the tool.
        let command = CombineBodiesCommand(
            title: "Subtract", targetsBefore: [bodies[a.body]!, bodies[c.body]!],
            toolsBefore: [bodies[t.body]!], results: [a.body: results[0]],
            keepTargets: false, keepTools: false, orderBefore: doc.bodies.map(\.id))
        command.apply(to: &doc)
        XCTAssertEqual(doc.bodies.map(\.id), [a.body, b.body])
        XCTAssertEqual(MeasureKit.volume(of: doc.bodies[0]), 800, accuracy: 0.5)
        for used in [c.body, t.body] {
            XCTAssertEqual(doc.newBodyName(for: used, taken: Set(doc.bodies.map(\.name))),
                           before.first { $0.id == used }?.name, "a used-up body's name is kept for it")
        }
        command.revert(in: &doc)
        XCTAssertEqual(doc.bodies.map(\.id), before.map(\.id))
        for (restored, original) in zip(doc.bodies, before) {
            XCTAssertEqual(MeasureKit.volume(of: restored), MeasureKit.volume(of: original), accuracy: 0.01)
        }
    }

    func testCombineCommandKeepingTargetsAppendsCopies() {
        let a = Box(), t = Box()
        let bodies = liveBodies([(a, -5, 5), (t, 3, 17)])
        var doc = DesignDocument()
        doc.bodies = [bodies[a.body]!, bodies[t.body]!]
        doc.bodies[0].name = "Body 1"
        doc.bodies[1].name = "Body 2"
        let order = doc.bodies.map(\.id)
        var copy = bodies[a.body]!
        copy = Body(id: BodyID(), name: copy.name, transform: .identity, primitive: nil,
                    euclidMesh: copy.euclidMesh(), revision: 0)
        let command = CombineBodiesCommand(
            title: "Subtract", targetsBefore: [bodies[a.body]!], toolsBefore: [bodies[t.body]!],
            results: [a.body: copy], keepTargets: true, keepTools: false, orderBefore: order)
        command.apply(to: &doc)
        XCTAssertEqual(doc.bodies.map(\.id), [a.body, copy.id])
        XCTAssertEqual(doc.bodies.map(\.name), ["Body 1", "Body 3"], "never the kept original's name")
        command.revert(in: &doc)
        XCTAssertEqual(doc.bodies.map(\.id), order)
    }
}
