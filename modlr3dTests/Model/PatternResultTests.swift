//
//  PatternResultTests.swift
//  modlr3dTests
//
//  A pattern with a result (Union, Subtract, Intersect) as pure values: the
//  replay, the live build's refusals, copy names, output ids and the
//  recorded step. Pegs 4 × 4 × 40 mm run through a 100 × 40 × 10 mm plate,
//  so each peg has 160 mm³ inside it.
//

import XCTest
import simd
@testable import modlr3d

@MainActor
final class PatternResultTests: XCTestCase {

    private struct Box {
        let node = FeatureID()
        let body = BodyID()
        var ref: BodyRef { BodyRef(producer: node, bodyID: body) }
    }

    private func boxNode(_ box: Box, x: Double, y: Double = 0, width: Double, depth: Double,
                         height: Double) -> FeatureNode {
        var placement = Transform3D.identity
        placement.translation = SIMD3(x, y, 0)
        return FeatureNode(id: box.node, name: "Box",
                           kind: .primitive(spec: .box(width: width, depth: depth, height: height),
                                            placement: placement),
                           outputBodyIDs: [box.body])
    }

    private func plateNode(_ box: Box, x: Double = 0, width: Double = 100) -> FeatureNode {
        boxNode(box, x: x, width: width, depth: 40, height: 10)
    }

    /// Through the plate whether a box sits on its placement or is centred on it.
    private func pegNode(_ box: Box, x: Double = -30, width: Double = 4) -> FeatureNode {
        boxNode(box, x: x, y: -10, width: width, depth: 4, height: 40)
    }

    private func spec(count: Int, spacing: Double = 20) -> PatternSpec {
        PatternSpec(kind: .linear, directions: [PatternDirection(axis: SIMD3(1, 0, 0), distance: spacing, count: count)])
    }

    private func patternNode(_ id: FeatureID = FeatureID(), sources: [Box], spec: PatternSpec,
                             op: BooleanIntent.Op, targets: [Box], copies: [BodyID]? = nil) -> FeatureNode {
        let result = BooleanIntent(op: op, resolvedTargets: targets.map(\.ref))
        return FeatureNode(id: id, name: "Pattern", kind: .pattern(
            body: sources[0].ref, spec: spec,
            extraBodies: sources.count > 1 ? sources.dropFirst().map(\.ref) : nil, result: result),
            outputBodyIDs: PatternBuild.outputIDs(
                sources: sources.map(\.body), result: result,
                copies: copies ?? (0..<(sources.count * (spec.instanceCount - 1))).map { _ in BodyID() }))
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

    // MARK: Replay

    func testUnionJoinsPegsAndPlateIntoOneSolid() throws {
        let plate = Box(), peg = Box(), pattern = FeatureID()
        let result = evaluate([plateNode(plate), pegNode(peg),
                               patternNode(pattern, sources: [peg], spec: spec(count: 4), op: .union, targets: [plate])])
        XCTAssertNil(result.errors[pattern], "\(result.errors)")
        XCTAssertEqual(ids(result), [plate.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, plate.body)), 40_000 + 4 * (640 - 160), accuracy: 1)
        let body = try XCTUnwrap(result.bodies.first)
        XCTAssertNotNil(body.brep, "an exact solid")
        XCTAssertEqual(OCCTKernel.solidCount(try XCTUnwrap(body.brep)), 1)
    }

    func testSubtractCutsOneHolePerInstanceAndUsesUpTheSources() throws {
        let plate = Box(), peg = Box(), pattern = FeatureID()
        let result = evaluate([plateNode(plate), pegNode(peg),
                               patternNode(pattern, sources: [peg], spec: spec(count: 4), op: .subtract, targets: [plate])])
        XCTAssertNil(result.errors[pattern], "\(result.errors)")
        XCTAssertEqual(ids(result), [plate.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, plate.body)), 40_000 - 4 * 160, accuracy: 1)
        XCTAssertNotNil(result.bodies.first?.brep)
    }

    func testIntersectKeepsWhatThePlateSharesWithThePegs() throws {
        let plate = Box(), peg = Box(), pattern = FeatureID()
        let result = evaluate([plateNode(plate), pegNode(peg),
                               patternNode(pattern, sources: [peg], spec: spec(count: 4), op: .intersect, targets: [plate])])
        XCTAssertNil(result.errors[pattern], "\(result.errors)")
        XCTAssertEqual(ids(result), [plate.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, plate.body)), 4 * 160, accuracy: 1)
    }

    func testSubtractFromSeveralTargets() throws {
        let left = Box(), right = Box(), peg = Box(), pattern = FeatureID()
        let result = evaluate([plateNode(left, x: -25.5, width: 49), plateNode(right, x: 25.5, width: 49), pegNode(peg),
                               patternNode(pattern, sources: [peg], spec: spec(count: 4), op: .subtract,
                                           targets: [left, right])])
        XCTAssertNil(result.errors[pattern], "\(result.errors)")
        XCTAssertEqual(ids(result), [left.body, right.body])
        for id in [left.body, right.body] {
            XCTAssertEqual(try XCTUnwrap(volume(result, id)), 49 * 400 - 2 * 160, accuracy: 1)
        }
    }

    func testATargetWithNothingLeftGoes() throws {
        let plate = Box(), far = Box(), peg = Box(), pattern = FeatureID()
        let result = evaluate([plateNode(plate), plateNode(far, x: 500), pegNode(peg),
                               patternNode(pattern, sources: [peg], spec: spec(count: 4), op: .intersect,
                                           targets: [plate, far])])
        XCTAssertNil(result.errors[pattern], "\(result.errors)")
        XCTAssertEqual(ids(result), [plate.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, plate.body)), 4 * 160, accuracy: 1)
    }

    func testUnionWithoutTargetsKeepsTheSourceID() throws {
        let peg = Box(), pattern = FeatureID()
        let result = evaluate([pegNode(peg, x: 0, width: 30),
                               patternNode(pattern, sources: [peg], spec: spec(count: 3), op: .union, targets: [])])
        XCTAssertNil(result.errors[pattern], "\(result.errors)")
        XCTAssertEqual(ids(result), [peg.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, peg.body)), 70 * 4 * 40, accuracy: 1)
    }

    func testAMissingTargetIsAnErrorAndLeavesTheBodies() throws {
        let plate = Box(), peg = Box(), gone = Box(), pattern = FeatureID()
        let result = evaluate([plateNode(plate), pegNode(peg),
                               patternNode(pattern, sources: [peg], spec: spec(count: 4), op: .subtract,
                                           targets: [plate, gone])])
        XCTAssertNotNil(result.errors[pattern])
        XCTAssertEqual(ids(result), [plate.body, peg.body])
        XCTAssertEqual(try XCTUnwrap(volume(result, plate.body)), 40_000, accuracy: 1)
    }

    /// The replay refuses what the live tool refuses, and says the same.
    func testAReplayThatDoesNotTouchFailsAndLeavesTheBodies() throws {
        let peg = Box(), apart = FeatureID()
        let union = evaluate([pegNode(peg),
                              patternNode(apart, sources: [peg], spec: spec(count: 2, spacing: 50), op: .union, targets: [])])
        XCTAssertEqual(union.errors[apart], .kernelFailure(PatternBuild.nothingTouchesMessage))
        XCTAssertEqual(ids(union), [peg.body])
        XCTAssertEqual(try XCTUnwrap(volume(union, peg.body)), 640, accuracy: 1)

        let plate = Box(), far = Box(), missed = FeatureID()
        let cut = evaluate([plateNode(plate), plateNode(far, x: 500), pegNode(peg),
                            patternNode(missed, sources: [peg], spec: spec(count: 4), op: .subtract,
                                        targets: [plate, far])])
        guard case .kernelFailure? = cut.errors[missed] else { return XCTFail("\(cut.errors)") }
        XCTAssertEqual(ids(cut), [plate.body, far.body, peg.body])
        XCTAssertEqual(try XCTUnwrap(volume(cut, plate.body)), 40_000, accuracy: 1)
    }

    /// Boxes that meet but bodies that do not: only the kernel can tell.
    func testAUnionOfPiecesWhoseBoxesMeetFails() throws {
        let rod = Box(), pattern = FeatureID()
        let node = FeatureNode(id: rod.node, name: "Rod",
                               kind: .primitive(spec: .cylinder(radius: 5, height: 10), placement: .identity),
                               outputBodyIDs: [rod.body])
        // 9 along X and 9 along Z: the boxes overlap, the round sides are 2.7 apart.
        let diagonal = PatternSpec(kind: .linear, directions: [
            PatternDirection(axis: simd_normalize(SIMD3(1, 0, 1)), distance: 9 * 2.0.squareRoot(), count: 2)])
        let result = evaluate([node, patternNode(pattern, sources: [rod], spec: diagonal, op: .union, targets: [])])
        XCTAssertEqual(result.errors[pattern], .kernelFailure(PatternBuild.nothingTouchesMessage))
        XCTAssertEqual(ids(result), [rod.body])
    }

    /// Rows of three that touch, 50 apart: one body per row. The first row
    /// wears the original's id, the other its first copy's.
    func testAUnionJoinsEachGroupThatTouches() throws {
        let peg = Box(), pattern = FeatureID()
        let grid = PatternSpec(kind: .linear, directions: [
            PatternDirection(axis: SIMD3(1, 0, 0), distance: 4, count: 3),
            PatternDirection(axis: SIMD3(0, 0, 1), distance: 50, count: 2)])
        let copies = (0..<5).map { _ in BodyID() }
        let node = patternNode(pattern, sources: [peg], spec: grid, op: .union, targets: [], copies: copies)
        let result = evaluate([pegNode(peg), node])
        XCTAssertNil(result.errors[pattern], "\(result.errors)")
        XCTAssertEqual(result.bodies.count, 2)
        XCTAssertTrue(ids(result).contains(peg.body))
        XCTAssertTrue(ids(result).isSubset(of: node.outputBodyIDs))
        for body in result.bodies { XCTAssertEqual(MeasureKit.volume(of: body), 3 * 640, accuracy: 1) }
        XCTAssertEqual(ids(evaluate([pegNode(peg), node])), ids(result), "a replay leaves the same bodies")

        let live = PatternBuild.run(.init(kind: .union, sources: [try XCTUnwrap(bodies([pegNode(peg)])[peg.body])],
                                          targets: [], spec: grid, copyIDs: copies), isCancelled: { false })
        guard case let .bodies(made, kept, _) = live else { return XCTFail("\(live)") }
        XCTAssertEqual(Set(made.map(\.id)), ids(result), "the live build and the replay agree")
        XCTAssertTrue(kept.isEmpty)
    }

    /// The plate takes the pegs that go through it; the others, and a target
    /// nothing reaches, stay as they are.
    func testAUnionLeavesWhatTouchesNothingAlone() throws {
        let plate = Box(), far = Box(), peg = Box(), pattern = FeatureID()
        let nodes = [plateNode(plate), plateNode(far, x: 500), pegNode(peg)]
        let node = patternNode(pattern, sources: [peg], spec: spec(count: 3, spacing: 60), op: .union,
                               targets: [plate, far])
        let result = evaluate(nodes + [node])
        XCTAssertNil(result.errors[pattern], "\(result.errors)")
        XCTAssertEqual(ids(result), [plate.body, far.body, try XCTUnwrap(node.outputBodyIDs.last)])
        XCTAssertEqual(try XCTUnwrap(volume(result, plate.body)), 40_000 + 2 * (640 - 160), accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(volume(result, far.body)), 40_000, accuracy: 1)
        XCTAssertEqual(try XCTUnwrap(volume(result, try XCTUnwrap(node.outputBodyIDs.last))), 640, accuracy: 1)

        let b = bodies(nodes)
        let live = PatternBuild.run(.init(kind: .union, sources: [try XCTUnwrap(b[peg.body])],
                                          targets: [try XCTUnwrap(b[plate.body]), try XCTUnwrap(b[far.body])],
                                          spec: spec(count: 3, spacing: 60), copyIDs: Array(node.outputBodyIDs.suffix(2))),
                                    isCancelled: { false })
        guard case let .bodies(made, kept, _) = live else { return XCTFail("\(live)") }
        XCTAssertEqual(made.map(\.id), [plate.body, try XCTUnwrap(node.outputBodyIDs.last)])
        XCTAssertEqual(kept, [far.body])
    }

    /// Edge to edge is not touching: two blocks at a corner stay two.
    func testAUnionDoesNotJoinAcrossAnEdge() throws {
        let peg = Box(), pattern = FeatureID()
        let steps = PatternSpec(kind: .linear, directions: [
            PatternDirection(axis: simd_normalize(SIMD3(1, 0, 1)), distance: 4 * 2.0.squareRoot(), count: 2)])
        let result = evaluate([pegNode(peg), patternNode(pattern, sources: [peg], spec: steps, op: .union, targets: [])])
        XCTAssertEqual(result.errors[pattern], .kernelFailure(PatternBuild.nothingTouchesMessage))
    }

    /// Recorded before a union could leave several bodies: only the first id.
    func testAnOlderUnionStepStillReplays() throws {
        let plate = Box(), peg = Box(), pattern = FeatureID()
        var node = patternNode(pattern, sources: [peg], spec: spec(count: 4), op: .union, targets: [plate])
        node.outputBodyIDs = [plate.body]
        let joined = evaluate([plateNode(plate), pegNode(peg), node])
        XCTAssertNil(joined.errors[pattern], "\(joined.errors)")
        XCTAssertEqual(ids(joined), [plate.body])
        node.kind = patternNode(sources: [peg], spec: spec(count: 3, spacing: 60), op: .union, targets: [plate]).kind
        let short = evaluate([plateNode(plate), pegNode(peg), node])
        XCTAssertNotNil(short.errors[pattern], "never an id made up in a replay")
        XCTAssertEqual(ids(short), [plate.body, peg.body])
    }

    // MARK: The original as the target

    /// Blocks 20 wide every 15: the first copy covers 5 mm of the original.
    func testTheCopiesCutOrIntersectTheOriginal() throws {
        for (op, width) in [(BooleanIntent.Op.subtract, 15.0), (.intersect, 5)] {
            let block = Box(), pattern = FeatureID(), overlap = spec(count: 3, spacing: 15)
            let source = pegNode(block, x: 0, width: 20)
            let node = patternNode(pattern, sources: [block], spec: overlap, op: op, targets: [block])
            XCTAssertEqual(node.consumedBodyIDs, [block.body])
            let result = evaluate([source, node])
            XCTAssertNil(result.errors[pattern], "\(op): \(result.errors)")
            XCTAssertEqual(ids(result), [block.body], "\(op): the original is what is left")
            XCTAssertEqual(try XCTUnwrap(volume(result, block.body)), width * 160, accuracy: 1, "\(op)")
            XCTAssertNotNil(result.bodies.first?.brep)

            let body = try XCTUnwrap(bodies([source])[block.body])
            let live = PatternBuild.run(.init(kind: try XCTUnwrap(op.kernelKind), sources: [body], targets: [body],
                                              spec: overlap), isCancelled: { false })
            guard case let .bodies(made, _, _) = live else { XCTFail("\(live)"); continue }
            XCTAssertEqual(made.map(\.id), [block.body])
            XCTAssertEqual(MeasureKit.volume(of: try XCTUnwrap(made.first)), width * 160, accuracy: 1)
        }
    }

    func testCopiesClearOfTheOriginalCannotCutIt() throws {
        let block = Box(), pattern = FeatureID()
        let result = evaluate([pegNode(block), patternNode(pattern, sources: [block], spec: spec(count: 3), op: .subtract,
                                                           targets: [block])])
        XCTAssertNotNil(result.errors[pattern])
        XCTAssertEqual(ids(result), [block.body])
    }

    /// Sizes that single precision rounds: the boxes fall just short of each
    /// other, the solids do not.
    func testCopiesFaceToFaceJoin() throws {
        for (x, width) in [(0.0, 10.3), (7.7, 10.2), (-30.1, 0.7), (512.3, 33.3)] {
            let peg = Box(), pattern = FeatureID(), flush = spec(count: 3, spacing: width)
            let source = pegNode(peg, x: x, width: width)
            let body = try XCTUnwrap(bodies([source])[peg.body])
            let live = PatternBuild.run(.init(kind: .union, sources: [body], targets: [], spec: flush),
                                        isCancelled: { false })
            guard case .bodies = live else { XCTFail("\(width) at \(x): \(live)"); continue }
            let replay = evaluate([source, patternNode(pattern, sources: [peg], spec: flush, op: .union, targets: [])])
            XCTAssertNil(replay.errors[pattern], "\(width) at \(x)")
            XCTAssertEqual(try XCTUnwrap(volume(replay, peg.body)), 3 * width * 160, accuracy: 1)
        }
    }

    // MARK: Copy names

    func testCopyNamesAreDistinctAndKeyedByGridPosition() throws {
        let peg = Box()
        let built = evaluate([pegNode(peg)])
        let body = try XCTUnwrap(built.bodies.first)
        XCTAssertNotNil(body.brep)
        let creator = FeatureID()
        let names = Dictionary(uniqueKeysWithValues: (1...6).map {
            ($0, ElementName(creator: creator, source: .kernelFace(index: $0)))
        })
        let source = BooleanCore.Operand(body: body, names: names)
        let operation = FeatureID()
        let three = try XCTUnwrap(PatternBuild.operands(sources: [source], spec: spec(count: 3), operation: operation))
        let four = try XCTUnwrap(PatternBuild.operands(sources: [source], spec: spec(count: 4), operation: operation))
        XCTAssertEqual(three.count, 3)
        XCTAssertEqual(four.count, 4)
        XCTAssertEqual(three[1].names, four[1].names, "copy (1,0,0) keeps its names when the quantity grows")
        let all = three.flatMap { Array($0.names.values) }
        XCTAssertEqual(Set(all).count, all.count, "no two faces of the original or its copies share a name")
        for copy in three.dropFirst() {
            XCTAssertNotEqual(copy.body.id, body.id)
            XCTAssertTrue(copy.body.brep === body.brep, "copies share the original's solid")
        }
    }

    // MARK: Live build

    private func bodies(_ nodes: [FeatureNode]) -> [BodyID: Body] {
        Dictionary(uniqueKeysWithValues: evaluate(nodes).bodies.map { ($0.id, $0) })
    }

    func testRunRefusesByBoundsBeforeTheKernel() throws {
        let plate = Box(), far = Box(), peg = Box()
        let b = bodies([plateNode(plate), plateNode(far, x: 500), pegNode(peg)])
        let source = try XCTUnwrap(b[peg.body]), farBody = try XCTUnwrap(b[far.body])

        let apart = PatternBuild.run(.init(kind: .union, sources: [source], targets: [], spec: spec(count: 2, spacing: 50)),
                                     isCancelled: { false })
        guard case let .failed(message) = apart else { return XCTFail("\(apart)") }
        XCTAssertEqual(message, PatternBuild.nothingTouchesMessage)

        let untouched = PatternBuild.run(.init(kind: .subtract, sources: [source], targets: [farBody], spec: spec(count: 4)),
                                         isCancelled: { false })
        guard case let .failed(cut) = untouched else { return XCTFail("\(untouched)") }
        XCTAssertTrue(cut.contains(farBody.name))

        let none = PatternBuild.run(.init(kind: .intersect, sources: [source], targets: [farBody], spec: spec(count: 4)),
                                    isCancelled: { false })
        guard case .empty = none else { return XCTFail("\(none)") }
    }

    func testRunBuildsAndCanBeCancelled() throws {
        let plate = Box(), peg = Box()
        let b = bodies([plateNode(plate), pegNode(peg)])
        let request = PatternBuild.Request(kind: .subtract, sources: [try XCTUnwrap(b[peg.body])],
                                           targets: [try XCTUnwrap(b[plate.body])], spec: spec(count: 4))
        guard case let .bodies(out, _, usedMesh) = PatternBuild.run(request, isCancelled: { false }) else {
            return XCTFail("built")
        }
        XCTAssertFalse(usedMesh)
        XCTAssertEqual(out.map(\.id), [plate.body])
        XCTAssertEqual(MeasureKit.volume(of: try XCTUnwrap(out.first)), 40_000 - 640, accuracy: 1)
        guard case .cancelled = PatternBuild.run(request, isCancelled: { true }) else { return XCTFail("cancelled") }
    }

    // MARK: Recorded step

    func testOutputIDsAcrossResultEdits() {
        let source = BodyID(), other = BodyID(), target = BodyID()
        let three = spec(count: 3)
        let copies = PatternKit.remappedOutputIDs(oldSpec: three, oldSources: [source], oldOutputs: [],
                                                  newSpec: three, newSources: [source])
        let cut = BooleanIntent(op: .subtract, resolvedTargets: [BodyRef(producer: FeatureID(), bodyID: target)])
        XCTAssertEqual(PatternBuild.editedOutputs(oldSpec: three, oldSources: [source], oldOutputs: copies, oldResult: nil,
                                                  newSpec: three, newSources: [source], newResult: nil), copies)
        XCTAssertEqual(PatternBuild.editedOutputs(oldSpec: three, oldSources: [source], oldOutputs: copies, oldResult: nil,
                                                  newSpec: three, newSources: [source], newResult: cut), [target])
        let back = PatternBuild.editedOutputs(oldSpec: three, oldSources: [source], oldOutputs: [target], oldResult: cut,
                                              newSpec: three, newSources: [source], newResult: nil)
        XCTAssertEqual(back.count, 2)
        XCTAssertFalse(back.contains(target), "fresh ids for every copy")
        let union = BooleanIntent(op: .union, resolvedTargets: [])
        XCTAssertEqual(PatternBuild.editedOutputs(oldSpec: three, oldSources: [source], oldOutputs: [source],
                                                  oldResult: union, newSpec: three, newSources: [other],
                                                  newResult: union, replacing: source).first, other,
                       "a target-less union follows its new first source")
        // A union lists every body it can leave, and a copy keeps its id through it.
        let joined = PatternBuild.editedOutputs(oldSpec: three, oldSources: [source], oldOutputs: copies, oldResult: nil,
                                                newSpec: three, newSources: [source], newResult: union)
        XCTAssertEqual(joined, [source] + copies)
        let onto = BooleanIntent(op: .union, resolvedTargets: cut.resolvedTargets)
        // What Apply knows it left is all it lists, and the copies still carry on.
        let applied = PatternBuild.outputIDs(sources: [source], result: onto, copies: copies, left: [target])
        XCTAssertEqual(applied, [target] + copies)
        XCTAssertEqual(PatternBuild.editedOutputs(oldSpec: three, oldSources: [source], oldOutputs: applied, oldResult: onto,
                                                  newSpec: three, newSources: [source], newResult: onto),
                       [target, source] + copies)
        let four = PatternBuild.editedOutputs(oldSpec: three, oldSources: [source], oldOutputs: joined, oldResult: union,
                                              newSpec: spec(count: 4), newSources: [source], newResult: onto)
        XCTAssertEqual(Array(four.prefix(4)), [target, source] + copies)
        XCTAssertEqual(four.count, 5)
        XCTAssertEqual(PatternBuild.editedOutputs(oldSpec: spec(count: 4), oldSources: [source], oldOutputs: four,
                                                  oldResult: onto, newSpec: three, newSources: [source],
                                                  newResult: nil), copies)
        XCTAssertNil(PatternBuild.normalised(BooleanIntent(op: .newBody, resolvedTargets: [])))
    }

    func testRecordedOrderSurvivesTakingABodyOutAndBack() {
        let a = BodyID(), b = BodyID(), c = BodyID()
        XCTAssertEqual(PatternBuild.recordedOrder([b, a], [a, b]), [a, b])
        XCTAssertEqual(PatternBuild.recordedOrder([c, b, a], [a, b]), [a, b, c], "new bodies go last")
        XCTAssertEqual(PatternBuild.recordedOrder([c, b], [a, b]), [b, c])
        XCTAssertEqual(PatternBuild.recordedOrder([c], []), [c])
    }

    func testConsumedBodiesIncludeTheTargets() {
        let plate = Box(), peg = Box()
        let node = patternNode(sources: [peg], spec: spec(count: 3), op: .subtract, targets: [plate])
        XCTAssertEqual(node.consumedBodyIDs, [peg.body, plate.body])
        XCTAssertEqual(node.outputBodyIDs, [plate.body])
    }

    func testPayloadsRoundTripAndAnOldOneDecodes() throws {
        let plate = Box(), peg = Box()
        let old = FeatureKind.pattern(body: peg.ref, spec: spec(count: 3))
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("result"))
        guard case let .pattern(_, _, _, none) = try JSONDecoder().decode(FeatureKind.self, from: data) else {
            return XCTFail("pattern")
        }
        XCTAssertNil(none)
        let result = BooleanIntent(op: .intersect, resolvedTargets: [plate.ref])
        let encoded = try JSONEncoder().encode(FeatureKind.pattern(body: peg.ref, spec: spec(count: 3), result: result))
        guard case let .pattern(_, _, _, back) = try JSONDecoder().decode(FeatureKind.self, from: encoded) else {
            return XCTFail("pattern")
        }
        XCTAssertEqual(back, result)
    }

    func testAMergedProjectRemapsTheTargets() throws {
        var guest = DesignDocument()
        let plate = Box(), peg = Box()
        guest.features.nodes = [plateNode(plate), pegNode(peg),
                                patternNode(sources: [peg], spec: spec(count: 4), op: .subtract, targets: [plate])]
        let merged = ProjectMergeKit.insert(guest, into: DesignDocument()).document
        guard case let .pattern(_, _, _, result?)? = merged.features.nodes.last?.kind,
              let target = result.resolvedTargets.first else { return XCTFail("pattern lost its target") }
        XCTAssertEqual(target.producer, merged.features.nodes[0].id)
        XCTAssertEqual(target.bodyID, merged.features.nodes[0].outputBodyIDs.first)
        let replay = evaluate(merged.features.nodes)
        XCTAssertTrue(replay.errors.isEmpty, "\(replay.errors)")
        XCTAssertEqual(replay.bodies.count, 1)
    }

    /// An earlier edit can change what a Union joins after Apply listed it.
    func testAUnionAffectsEveryBodyItReads() {
        let plate = Box(), peg = Box()
        var step = patternNode(sources: [peg], spec: spec(count: 4), op: .union, targets: [plate])
        step.outputBodyIDs.removeAll { $0 == plate.body || $0 == peg.body }
        let graph = FeatureGraph(nodes: [plateNode(plate), pegNode(peg), step])
        XCTAssertTrue(EditorViewModel.stepAffectedBodies(step.id, in: graph).isSuperset(of: [plate.body, peg.body]))
        XCTAssertTrue(EditorViewModel.stepAffectedBodies(plate.node, in: graph).contains(peg.body))
    }

    func testALaterPatternResultAbsorbsAsABooleanDoes() {
        func absorbed(_ op: BooleanIntent.Op) -> Set<BodyID> {
            let plate = Box(), peg = Box()
            var document = DesignDocument()
            document.features.nodes = [plateNode(plate), pegNode(peg),
                                       patternNode(sources: [peg], spec: spec(count: 4), op: op, targets: [plate])]
            document.bodies = evaluate(document.features.nodes).bodies
            let affected = EditorViewModel.stepAffectedBodies(plate.node, in: document.features)
            XCTAssertTrue(affected.contains(plate.body))
            let out = EditorViewModel.stepAbsorbedBodies(plate.node, affected: affected, in: document)
            return out.contains(peg.body) ? [peg.body] : []
        }
        XCTAssertTrue(absorbed(.subtract).isEmpty, "a peg that only cut the plate is not merged into it")
        XCTAssertFalse(absorbed(.union).isEmpty, "a joined peg is")
    }
}
