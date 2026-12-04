//
//  BooleanKernelChoiceTests.swift
//  openshape3dTests
//
//  `evalBoolean` used to run the Euclid mesh CSG first and the OCCT boolean
//  second — then `adoptBRep` replaced render, edges AND euclid from OCCT's
//  tessellation, discarding the mesh result entirely.
//
//  It was not a cheap thing to discard. For a 10 mm box minus a Ø4 cylinder the
//  Euclid subtract takes ~4,877 ms against the OCCT boolean's ~1 ms, so a
//  drilled box took ~7 SECONDS to evaluate and every `DeleteFaceEvalTests` case
//  paid it in setup — including the ones that assert an error and do no
//  geometry at all. Trying OCCT first takes the same fixture to ~74 ms.
//
//  Nothing about the resulting body changes; only the work that produces it.
//  These tests pin both halves of that claim, because the speed is worthless if
//  the geometry moved.
//

import XCTest
import simd
import Euclid
@testable import openshape3d

final class BooleanKernelChoiceTests: XCTestCase {

    private final class RevisionSource {
        private var value: UInt64 = 0
        func next() -> UInt64 { value += 1; return value }
    }

    private let boxFeature = FeatureID()
    private let drillFeature = FeatureID()
    private let boxID = BodyID()
    private let toolID = BodyID()

    /// A 10 mm box with a Ø4 hole drilled through it, both operands analytic.
    private func drilledBox() -> EvalResult {
        let nodes = [
            FeatureNode(id: boxFeature, name: "Box",
                        kind: .primitive(spec: .box(width: 10, depth: 10, height: 10),
                                         placement: .identity),
                        outputBodyIDs: [boxID]),
            FeatureNode(id: drillFeature, name: "Drill",
                        kind: .primitive(spec: .cylinder(radius: 2, height: 30),
                                         placement: .identity),
                        outputBodyIDs: [toolID]),
            FeatureNode(id: FeatureID(), name: "Cut",
                        kind: .boolean(kind: .subtract,
                                       target: BodyRef(producer: boxFeature, bodyID: boxID),
                                       tools: [BodyRef(producer: drillFeature, bodyID: toolID)]),
                        outputBodyIDs: []),
        ]
        return FeatureGraph(nodes: nodes).evaluate(
            sketches: [], planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
    }

    /// The geometry must be exactly what it was: box minus cylinder, analytic,
    /// with the bore as one cylindrical face. This is the half that matters —
    /// a faster boolean that moved the shape would be a regression, not a fix.
    func testTheDrilledBoxIsUnchanged() throws {
        let body = try XCTUnwrap(drilledBox().bodies.first { $0.id == boxID })
        let brep = try XCTUnwrap(body.brep, "both operands are analytic")

        let counts = OCCTKernel.faceTypeCounts(brep)
        XCTAssertEqual(counts.cylindrical, 1, "the bore, as one analytic wall")
        XCTAssertEqual(counts.planar, 6, "the box's own six faces")

        let expected = 1000 - Double.pi * 4 * 10   // box minus the drilled cylinder
        XCTAssertEqual(MeasureKit.bodyVolume(body.render, scale: 1), expected, accuracy: 1.0)
    }

    /// …and it must not take seconds. A generous ceiling: the point is to catch
    /// a return to running BOTH kernels, which cost ~7 s here.
    func testAnAnalyticBooleanDoesNotAlsoRunTheMeshKernel() {
        let started = ProcessInfo.processInfo.systemUptime
        _ = drilledBox()
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        XCTAssertLessThan(elapsed, 2.0,
                          "a drilled box took ~7 s when the Euclid CSG ran first "
                          + "and was then discarded by adoptBRep")
    }

    /// The Euclid fallback must still work when an operand has NO brep, which
    /// is the case the reordering could most easily have broken: the mesh path
    /// is now only reached if OCCT declines.
    func testAMeshOnlyOperandStillBooleansThroughEuclid() throws {
        // A lofted body with a holed section deliberately has no brep
        // (ThruSections takes one wire per section) — a genuine mesh-only body
        // rather than one contrived for the test.
        let lower = SketchID(), upper = SketchID()
        let outerID = UUID(), innerID = UUID(), upperID = UUID()
        let lowerSketch = Sketch(id: lower, plane: .ground, entities: [
            .circle(id: outerID, center: .zero, radius: 6),
            .circle(id: innerID, center: .zero, radius: 2),
        ])
        var topPlane = SketchPlane.ground
        topPlane.origin = SIMD3(0, 6, 0)
        let upperSketch = Sketch(id: upper, plane: topPlane, entities: [
            .circle(id: upperID, center: .zero, radius: 4),
        ])
        let loftFeature = FeatureID(), loftID = BodyID()
        let cubeFeature = FeatureID(), cubeID = BodyID()
        let nodes = [
            FeatureNode(id: loftFeature, name: "Loft",
                        kind: .loft(sections: [
                            ProfileRef(sketchID: lower, entityIDs: [outerID],
                                       holeEntityIDs: [[innerID]], seedPoint: nil),
                            ProfileRef(sketchID: upper, entityIDs: [upperID],
                                       holeEntityIDs: [], seedPoint: nil),
                        ], boolean: BooleanIntent(op: .newBody, resolvedTargets: [])),
                        outputBodyIDs: [loftID]),
            FeatureNode(id: cubeFeature, name: "Box",
                        kind: .primitive(spec: .box(width: 4, depth: 4, height: 4),
                                         placement: .identity),
                        outputBodyIDs: [cubeID]),
            FeatureNode(id: FeatureID(), name: "Cut",
                        kind: .boolean(kind: .subtract,
                                       target: BodyRef(producer: loftFeature, bodyID: loftID),
                                       tools: [BodyRef(producer: cubeFeature, bodyID: cubeID)]),
                        outputBodyIDs: []),
        ]
        let result = FeatureGraph(nodes: nodes).evaluate(
            sketches: [lowerSketch, upperSketch], planes: [],
            naming: SignatureNaming(), nextRevision: RevisionSource().next)

        let body = try XCTUnwrap(result.bodies.first { $0.id == loftID })
        XCTAssertFalse(body.render.positions.isEmpty,
                       "a mesh-only operand must still boolean through Euclid")
        XCTAssertGreaterThan(MeasureKit.bodyVolume(body.render, scale: 1), 0)
    }

    // MARK: - Multi-tool FeatureGraph evalBoolean

    func testMultiToolUnionAndSubtractPreserveBRepNamesAndSupportDownstreamOffset() throws {
        let baseSketchID = SketchID()
        let baseRectID = UUID()
        let baseSketch = Sketch(id: baseSketchID, name: "Base", plane: .ground, entities: [
            .rect(id: baseRectID, min: SIMD2(-5, -5), max: SIMD2(5, 5)),
        ])

        var topPlane = SketchPlane.ground
        topPlane.origin = SIMD3(0, 10, 0)
        let spots: [(Double, Double)] = [(-2.5, -2.5), (2.5, -2.5), (0, 2.5)]
        let r = 1.0
        var sketches: [Sketch] = [baseSketch]
        var unionTools: [(SketchID, UUID, FeatureID, BodyID)] = []
        var cutTools: [(SketchID, UUID, FeatureID, BodyID)] = []
        for (x, z) in spots {
            let sidU = SketchID(), cidU = UUID()
            sketches.append(Sketch(id: sidU, name: "Peg", plane: topPlane, entities: [
                .circle(id: cidU, center: SIMD2(x, z), radius: r),
            ]))
            unionTools.append((sidU, cidU, FeatureID(), BodyID()))

            let sidC = SketchID(), cidC = UUID()
            sketches.append(Sketch(id: sidC, name: "Hole", plane: .ground, entities: [
                .circle(id: cidC, center: SIMD2(x, z), radius: r),
            ]))
            cutTools.append((sidC, cidC, FeatureID(), BodyID()))
        }

        // 1. Multi-tool union with 3 extruded cylinders + downstream offsetFace on a named face.
        let unionTargetFeature = FeatureID(), unionTargetID = BodyID()
        let unionBoolFeature = FeatureID()
        var unionNodes: [FeatureNode] = [
            FeatureNode(
                id: unionTargetFeature, name: "Base",
                kind: .extrude(
                    profile: ProfileRef(sketchID: baseSketchID, entityIDs: [baseRectID],
                                        holeEntityIDs: [], seedPoint: .zero),
                    plane: PlaneRef(source: .sketch(baseSketchID)),
                    distance: Expr(value: 10), symmetric: false,
                    boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                    extraProfiles: []),
                outputBodyIDs: [unionTargetID]),
        ]
        for (sid, cid, fid, bid) in unionTools {
            unionNodes.append(FeatureNode(
                id: fid, name: "Peg",
                kind: .extrude(
                    profile: ProfileRef(sketchID: sid, entityIDs: [cid],
                                        holeEntityIDs: [], seedPoint: .zero),
                    plane: PlaneRef(source: .sketch(sid)),
                    distance: Expr(value: 5), symmetric: false,
                    boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                    extraProfiles: []),
                outputBodyIDs: [bid]))
        }
        unionNodes.append(FeatureNode(
            id: unionBoolFeature, name: "Union",
            kind: .boolean(
                kind: .union,
                target: BodyRef(producer: unionTargetFeature, bodyID: unionTargetID),
                tools: unionTools.map { BodyRef(producer: $0.2, bodyID: $0.3) }),
            outputBodyIDs: []))

        let unionResult = FeatureGraph(nodes: unionNodes).evaluate(
            sketches: sketches, planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
        XCTAssertTrue(unionResult.errors.isEmpty, "\(unionResult.errors)")
        XCTAssertEqual(unionResult.bodies.map(\.id), [unionTargetID])
        let unionBody = try XCTUnwrap(unionResult.bodies.first)
        let unionBRep = try XCTUnwrap(unionBody.brep)
        let expectedUnionVol = 1000.0 + 3.0 * Double.pi * r * r * 5.0
        XCTAssertEqual(OCCTKernel.volume(unionBRep), expectedUnionVol, accuracy: 0.01)
        let kernelNames = try XCTUnwrap(unionResult.kernelNames[unionTargetID])
        XCTAssertFalse(kernelNames.isEmpty)

        // Pick the named top cap of the first unioned cylinder (y == 15) and offset it +1 mm.
        let table = try XCTUnwrap(unionResult.faceTables[unionTargetID])
        let pegCapEntry = try XCTUnwrap(table.entries.first {
            $0.elementName?.creator == unionTools[0].2
                && abs(Double($0.signature.centroid.y) - 15.0) < 0.05
        }, "peg top cap must retain its kernel name after multi-tool union")
        let targetRef = BodyRef(producer: unionTargetFeature, bodyID: unionTargetID)
        let offsetNode = FeatureNode(
            id: FeatureID(), name: "OffsetPeg",
            kind: .offsetFace(
                body: targetRef,
                faces: [FaceRef(body: targetRef, creator: unionTargetFeature,
                                role: pegCapEntry.role, signature: pegCapEntry.signature,
                                elementName: pegCapEntry.elementName)],
                distance: Expr(value: 1.0)),
            outputBodyIDs: [])
        let offsetResult = FeatureGraph(nodes: unionNodes + [offsetNode]).evaluate(
            sketches: sketches, planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
        XCTAssertTrue(offsetResult.errors.isEmpty, "\(offsetResult.errors)")
        let offsetBRep = try XCTUnwrap(offsetResult.bodies.first?.brep)
        XCTAssertEqual(OCCTKernel.volume(offsetBRep),
                       expectedUnionVol + Double.pi * r * r * 1.0, accuracy: 0.01)

        // 2. Multi-tool subtract with 3 extruded cylinders.
        let cutTargetFeature = FeatureID(), cutTargetID = BodyID()
        var cutNodes: [FeatureNode] = [
            FeatureNode(
                id: cutTargetFeature, name: "Base",
                kind: .extrude(
                    profile: ProfileRef(sketchID: baseSketchID, entityIDs: [baseRectID],
                                        holeEntityIDs: [], seedPoint: .zero),
                    plane: PlaneRef(source: .sketch(baseSketchID)),
                    distance: Expr(value: 10), symmetric: false,
                    boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                    extraProfiles: []),
                outputBodyIDs: [cutTargetID]),
        ]
        for (sid, cid, fid, bid) in cutTools {
            cutNodes.append(FeatureNode(
                id: fid, name: "Hole",
                kind: .extrude(
                    profile: ProfileRef(sketchID: sid, entityIDs: [cid],
                                        holeEntityIDs: [], seedPoint: .zero),
                    plane: PlaneRef(source: .sketch(sid)),
                    distance: Expr(value: 10), symmetric: false,
                    boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                    extraProfiles: []),
                outputBodyIDs: [bid]))
        }
        cutNodes.append(FeatureNode(
            id: FeatureID(), name: "Subtract",
            kind: .boolean(
                kind: .subtract,
                target: BodyRef(producer: cutTargetFeature, bodyID: cutTargetID),
                tools: cutTools.map { BodyRef(producer: $0.2, bodyID: $0.3) }),
            outputBodyIDs: []))
        let cutResult = FeatureGraph(nodes: cutNodes).evaluate(
            sketches: sketches, planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
        XCTAssertTrue(cutResult.errors.isEmpty, "\(cutResult.errors)")
        XCTAssertEqual(cutResult.bodies.map(\.id), [cutTargetID])
        let cutBRep = try XCTUnwrap(cutResult.bodies.first?.brep)
        XCTAssertEqual(OCCTKernel.volume(cutBRep),
                       1000.0 - 3.0 * Double.pi * r * r * 10.0, accuracy: 0.01)
        XCTAssertFalse((cutResult.kernelNames[cutTargetID] ?? [:]).isEmpty)
    }

    func testMultiToolIntersectStaysSequential() throws {
        // A = [-5, 5], B = [-5, 1], C = [-1, 5] along X -> (A ∩ B) ∩ C = [-1, 1] (vol 200),
        // whereas A ∩ (B ∪ C) = [-5, 5] (vol 1000).
        let fA = FeatureID(), idA = BodyID()
        let fB = FeatureID(), idB = BodyID()
        let fC = FeatureID(), idC = BodyID()
        let nodes = [
            FeatureNode(id: fA, name: "A",
                        kind: .primitive(spec: .box(width: 10, depth: 10, height: 10),
                                         placement: .identity),
                        outputBodyIDs: [idA]),
            FeatureNode(id: fB, name: "B",
                        kind: .primitive(spec: .box(width: 6, depth: 10, height: 10),
                                         placement: Transform3D(translation: SIMD3(-2, 0, 0))),
                        outputBodyIDs: [idB]),
            FeatureNode(id: fC, name: "C",
                        kind: .primitive(spec: .box(width: 6, depth: 10, height: 10),
                                         placement: Transform3D(translation: SIMD3(2, 0, 0))),
                        outputBodyIDs: [idC]),
            FeatureNode(id: FeatureID(), name: "Intersect",
                        kind: .boolean(
                            kind: .intersect,
                            target: BodyRef(producer: fA, bodyID: idA),
                            tools: [BodyRef(producer: fB, bodyID: idB),
                                    BodyRef(producer: fC, bodyID: idC)]),
                        outputBodyIDs: []),
        ]
        let result = FeatureGraph(nodes: nodes).evaluate(
            sketches: [], planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(result.bodies.map(\.id), [idA])
        let brep = try XCTUnwrap(result.bodies.first?.brep)
        XCTAssertEqual(OCCTKernel.volume(brep), 200.0, accuracy: 0.01)
    }

    func testMultiToolMixedAnalyticAndMeshToolSucceedsViaFallback() throws {
        let lower = SketchID(), upper = SketchID()
        let outerID = UUID(), innerID = UUID(), upperID = UUID()
        let lowerSketch = Sketch(id: lower, plane: .ground, entities: [
            .circle(id: outerID, center: .zero, radius: 3),
            .circle(id: innerID, center: .zero, radius: 1),
        ])
        var topPlane = SketchPlane.ground
        topPlane.origin = SIMD3(0, 12, 0)
        let upperSketch = Sketch(id: upper, plane: topPlane, entities: [
            .circle(id: upperID, center: .zero, radius: 2),
        ])
        let targetFeature = FeatureID(), targetID = BodyID()
        let cylFeature = FeatureID(), cylID = BodyID()
        let loftFeature = FeatureID(), loftID = BodyID()
        let nodes = [
            FeatureNode(id: targetFeature, name: "Box",
                        kind: .primitive(spec: .box(width: 10, depth: 10, height: 10),
                                         placement: .identity),
                        outputBodyIDs: [targetID]),
            FeatureNode(id: cylFeature, name: "Drill",
                        kind: .primitive(spec: .cylinder(radius: 1, height: 12),
                                         placement: Transform3D(translation: SIMD3(3, 0, 3))),
                        outputBodyIDs: [cylID]),
            FeatureNode(id: loftFeature, name: "Loft",
                        kind: .loft(sections: [
                            ProfileRef(sketchID: lower, entityIDs: [outerID],
                                       holeEntityIDs: [[innerID]], seedPoint: nil),
                            ProfileRef(sketchID: upper, entityIDs: [upperID],
                                       holeEntityIDs: [], seedPoint: nil),
                        ], boolean: BooleanIntent(op: .newBody, resolvedTargets: [])),
                        outputBodyIDs: [loftID]),
            FeatureNode(id: FeatureID(), name: "Cut",
                        kind: .boolean(
                            kind: .subtract,
                            target: BodyRef(producer: targetFeature, bodyID: targetID),
                            tools: [BodyRef(producer: cylFeature, bodyID: cylID),
                                    BodyRef(producer: loftFeature, bodyID: loftID)]),
                        outputBodyIDs: []),
        ]
        let result = FeatureGraph(nodes: nodes).evaluate(
            sketches: [lowerSketch, upperSketch], planes: [],
            naming: SignatureNaming(), nextRevision: RevisionSource().next)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        XCTAssertEqual(result.bodies.map(\.id), [targetID])
        let body = try XCTUnwrap(result.bodies.first)
        XCTAssertFalse(body.render.positions.isEmpty)
        let vol = MeasureKit.bodyVolume(body.render, scale: 1)
        XCTAssertGreaterThan(vol, 0)
        XCTAssertLessThan(vol, 1000)
    }

    func testMultiToolTangentAndCoincidentToolsSucceedInFeatureGraph() throws {
        // Externally tangent cylinders (touching along x = 0) and coincident
        // identical cylinders evaluated through FeatureGraph.evalBoolean.
        let targetF = FeatureID(), targetID = BodyID()
        let cyl1F = FeatureID(), cyl1ID = BodyID()
        let cyl2F = FeatureID(), cyl2ID = BodyID()
        let tangentCutNodes = [
            FeatureNode(id: targetF, name: "Box",
                        kind: .primitive(spec: .box(width: 20, depth: 20, height: 10),
                                         placement: .identity),
                        outputBodyIDs: [targetID]),
            FeatureNode(id: cyl1F, name: "Cyl1",
                        kind: .primitive(spec: .cylinder(radius: 2, height: 10),
                                         placement: Transform3D(translation: SIMD3(-2, 0, 0))),
                        outputBodyIDs: [cyl1ID]),
            FeatureNode(id: cyl2F, name: "Cyl2",
                        kind: .primitive(spec: .cylinder(radius: 2, height: 10),
                                         placement: Transform3D(translation: SIMD3(2, 0, 0))),
                        outputBodyIDs: [cyl2ID]),
            FeatureNode(id: FeatureID(), name: "Cut",
                        kind: .boolean(
                            kind: .subtract,
                            target: BodyRef(producer: targetF, bodyID: targetID),
                            tools: [BodyRef(producer: cyl1F, bodyID: cyl1ID),
                                    BodyRef(producer: cyl2F, bodyID: cyl2ID)]),
                        outputBodyIDs: []),
        ]
        let tangentCut = FeatureGraph(nodes: tangentCutNodes).evaluate(
            sketches: [], planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
        XCTAssertTrue(tangentCut.errors.isEmpty, "\(tangentCut.errors)")
        let cutBRep = try XCTUnwrap(tangentCut.bodies.first { $0.id == targetID }?.brep)
        XCTAssertTrue(OCCTKernel.healthReport(for: cutBRep).isValid)
        XCTAssertEqual(OCCTKernel.volume(cutBRep), 4000.0 - 2.0 * Double.pi * 4.0 * 10.0, accuracy: 0.05)

        // Coincident identical cylinders subtracted in one multi-tool boolean.
        let co1F = FeatureID(), co1ID = BodyID()
        let co2F = FeatureID(), co2ID = BodyID()
        let coincidentCutNodes = [
            FeatureNode(id: targetF, name: "Box",
                        kind: .primitive(spec: .box(width: 20, depth: 20, height: 10),
                                         placement: .identity),
                        outputBodyIDs: [targetID]),
            FeatureNode(id: co1F, name: "CylA",
                        kind: .primitive(spec: .cylinder(radius: 2, height: 10),
                                         placement: .identity),
                        outputBodyIDs: [co1ID]),
            FeatureNode(id: co2F, name: "CylB",
                        kind: .primitive(spec: .cylinder(radius: 2, height: 10),
                                         placement: .identity),
                        outputBodyIDs: [co2ID]),
            FeatureNode(id: FeatureID(), name: "Cut",
                        kind: .boolean(
                            kind: .subtract,
                            target: BodyRef(producer: targetF, bodyID: targetID),
                            tools: [BodyRef(producer: co1F, bodyID: co1ID),
                                    BodyRef(producer: co2F, bodyID: co2ID)]),
                        outputBodyIDs: []),
        ]
        let coincidentCut = FeatureGraph(nodes: coincidentCutNodes).evaluate(
            sketches: [], planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
        XCTAssertTrue(coincidentCut.errors.isEmpty, "\(coincidentCut.errors)")
        let coCutBRep = try XCTUnwrap(coincidentCut.bodies.first { $0.id == targetID }?.brep)
        XCTAssertTrue(OCCTKernel.healthReport(for: coCutBRep).isValid)
        XCTAssertEqual(OCCTKernel.volume(coCutBRep), 4000.0 - Double.pi * 4.0 * 10.0, accuracy: 0.05)
    }

    func testMultiToolRefusalFallingBackToSequentialStillSurfacesKernelFailure() throws {
        // When the group multi-tool boolean refuses (here: the combined cut leaves
        // no solid) and falls through to the sequential loop, the sequential OCCT
        // hop must still surface `.kernelFailure` rather than silently succeeding
        // or falling back to Euclid.
        let targetF = FeatureID(), targetID = BodyID()
        let tool1F = FeatureID(), tool1ID = BodyID()
        let tool2F = FeatureID(), tool2ID = BodyID()
        let boolF = FeatureID()
        let nodes = [
            FeatureNode(id: targetF, name: "Box",
                        kind: .primitive(spec: .box(width: 10, depth: 10, height: 10),
                                         placement: .identity),
                        outputBodyIDs: [targetID]),
            FeatureNode(id: tool1F, name: "HalfLeft",
                        kind: .primitive(spec: .box(width: 6, depth: 12, height: 12),
                                         placement: Transform3D(translation: SIMD3(-3, 0, 0))),
                        outputBodyIDs: [tool1ID]),
            FeatureNode(id: tool2F, name: "HalfRight",
                        kind: .primitive(spec: .box(width: 6, depth: 12, height: 12),
                                         placement: Transform3D(translation: SIMD3(3, 0, 0))),
                        outputBodyIDs: [tool2ID]),
            FeatureNode(id: boolF, name: "CutAll",
                        kind: .boolean(
                            kind: .subtract,
                            target: BodyRef(producer: targetF, bodyID: targetID),
                            tools: [BodyRef(producer: tool1F, bodyID: tool1ID),
                                    BodyRef(producer: tool2F, bodyID: tool2ID)]),
                        outputBodyIDs: []),
        ]
        let result = FeatureGraph(nodes: nodes).evaluate(
            sketches: [], planes: [], naming: SignatureNaming(),
            nextRevision: RevisionSource().next)
        guard case .kernelFailure? = result.errors[boolF] else {
            return XCTFail("expected .kernelFailure when sequential fallback also leaves no solid, got \(String(describing: result.errors[boolF]))")
        }
    }
}
