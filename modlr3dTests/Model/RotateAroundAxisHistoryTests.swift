//
//  RotateAroundAxisHistoryTests.swift
//  modlr3dTests
//
//  Pure-value tests for FeatureKind.rotateAroundAxis(design:) and
//  evalRotateAroundAxis: Codable round-trip, legacy document replay,
//  upstream-edit replay with FaceRef/EdgeRef re-resolution, variable-driven
//  angle expressions, missing-target errors, History row metadata, and
//  AgentExec validation for feature.rotateAroundAxis.
//

import Euclid
import XCTest
import simd
@testable import modlr3d

@MainActor
final class RotateAroundAxisHistoryTests: XCTestCase {

    private final class RevisionSource {
        private var value: UInt64 = 0
        func next() -> UInt64 { value += 1; return value }
    }

    private func evaluate(
        _ graph: FeatureGraph,
        sketches: [Sketch] = [],
        revisions: RevisionSource = RevisionSource()
    ) -> EvalResult {
        graph.evaluate(
            sketches: sketches,
            planes: [],
            naming: SignatureNaming(),
            nextRevision: revisions.next)
    }

    private func rectSketch(
        id: SketchID,
        entityID: UUID,
        min lo: SIMD2<Double>,
        max hi: SIMD2<Double>
    ) -> Sketch {
        Sketch(
            id: id,
            name: "Base",
            plane: .ground,
            entities: [.rect(id: entityID, min: lo, max: hi)]
        )
    }

    private func topZFaceRef(
        bodyID: BodyID,
        producer: FeatureID,
        in result: EvalResult
    ) throws -> FaceRef {
        let table = try XCTUnwrap(result.faceTables[bodyID])
        let entry = try XCTUnwrap(
            table.entries
                .filter { if case .planar = $0.signature.kind { return true } else { return false } }
                .max { $0.signature.normal.z < $1.signature.normal.z }
        )
        return FaceRef(
            body: BodyRef(producer: producer, bodyID: bodyID),
            creator: producer,
            role: entry.role,
            signature: entry.signature,
            elementName: entry.elementName
        )
    }

    private func topFrontEdgeRef(
        bodyID: BodyID,
        producer: FeatureID,
        in result: EvalResult
    ) throws -> EdgeRef {
        let body = try XCTUnwrap(result.bodies.first { $0.id == bodyID })
        let edges = EdgeTopology.selectableEdges(from: body.render)
        // Pick an edge near the top (+Z) face with horizontal direction.
        let picked = try XCTUnwrap(
            edges.max { ($0.midpoint.z + (-$0.midpoint.y)) < ($1.midpoint.z + (-$1.midpoint.y)) }
        )
        var faceNames: EdgeName?
        if let brep = body.brep,
           let names = result.kernelNames[bodyID], !names.isEmpty {
            let edgeNames = ElementNaming.edgeNames(
                adjacency: OCCTKernel.edgeFaceAdjacency(brep),
                names: names
            )
            if let k = picked.kernelEdge {
                faceNames = edgeNames[k]
            } else {
                let mid = picked.midpoint
                let idx = OCCTKernel.nearestEdgeIndex(
                    brep,
                    to: SIMD3(Double(mid.x), Double(mid.y), Double(mid.z)),
                    tolerance: OCCTKernel.matchTolerance(for: brep)
                )
                faceNames = idx.flatMap { edgeNames[$0] }
            }
        }
        return EdgeRef(
            body: BodyRef(producer: producer, bodyID: bodyID),
            signature: EdgeTopology.signature(of: picked),
            faceNames: faceNames
        )
    }

    // MARK: 1. Codable round-trip

    func testCodableRoundTripOfRotateAroundAxisNode() throws {
        let bodyRef = BodyRef(producer: FeatureID(), bodyID: BodyID())
        let faceRef = FaceRef(
            body: bodyRef,
            creator: bodyRef.producer,
            role: .boxFace(.pz),
            signature: FaceSignature(
                kind: .planar,
                normal: SIMD3(0, 0, 1),
                centroid: SIMD3(5, 5, 10),
                area: 100,
                planeOffset: 10
            )
        )
        let edgeRef = EdgeRef(
            body: bodyRef,
            signature: EdgeSignature(
                midpoint: SIMD3(5, 0, 10),
                direction: SIMD3(1, 0, 0),
                length: 10,
                normalA: SIMD3(0, 0, 1),
                normalB: SIMD3(0, -1, 0)
            )
        )
        let design = RotateAroundAxisDesign(
            bodies: [bodyRef],
            faces: [faceRef],
            edges: [edgeRef],
            axisPoint: SIMD3(1, 2, 3),
            axisDirection: SIMD3(0, 1, 0),
            angle: Expr(value: 35, formula: "tiltAngle"),
            copy: false
        )
        let node = FeatureNode(
            id: FeatureID(),
            name: "Rotate Around Axis",
            kind: .rotateAroundAxis(design: design),
            outputBodyIDs: [BodyID()]
        )

        let data = try JSONEncoder().encode(node)
        let decoded = try JSONDecoder().decode(FeatureNode.self, from: data)
        XCTAssertEqual(decoded.id, node.id)
        XCTAssertEqual(decoded.name, node.name)
        XCTAssertEqual(decoded.outputBodyIDs, node.outputBodyIDs)
        guard case let .rotateAroundAxis(decodedDesign) = decoded.kind else {
            return XCTFail("expected .rotateAroundAxis")
        }
        XCTAssertEqual(decodedDesign, design)
        XCTAssertEqual(decodedDesign.angle.formula, "tiltAngle")
        XCTAssertEqual(decodedDesign.angle.value, 35)
    }

    // MARK: 2. Older document without .rotateAroundAxis decodes and replays unchanged

    func testOlderDocumentWithoutRotateAroundAxisDecodesAndReplaysUnchanged() throws {
        let boxID = BodyID()
        let boxFeature = FeatureID()
        let transformFeature = FeatureID()
        let delta = Transform3D(
            translation: SIMD3(0, 0, 0),
            rotation: simd_normalize(simd_quatd(angle: .pi / 2, axis: SIMD3(0, 0, 1))),
            scale: 1
        )
        let legacyGraph = FeatureGraph(nodes: [
            FeatureNode(
                id: boxFeature,
                name: "Box",
                kind: .primitive(spec: .box(width: 4, depth: 6, height: 8), placement: .identity),
                outputBodyIDs: [boxID]
            ),
            FeatureNode(
                id: transformFeature,
                name: "Rotate",
                kind: .transform(body: BodyRef(producer: boxFeature, bodyID: boxID), delta: delta),
                outputBodyIDs: [BodyID()]
            ),
        ])

        let decoded = try JSONDecoder().decode(FeatureGraph.self, from: JSONEncoder().encode(legacyGraph))
        let result = evaluate(decoded)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let body = try XCTUnwrap(result.bodies.first { $0.id == boxID })
        XCTAssertEqual(body.transform.rotation.vector, delta.rotation.vector)
        XCTAssertEqual(MeasureKit.volume(of: body), 4 * 6 * 8, accuracy: 1e-4)
    }

    // MARK: 3. Replay after upstream size edit (extruded taller/wider)

    func testReplayFaceAndEdgeRotateAfterUpstreamExtrudeResize() throws {
        let sketchID = SketchID()
        let rectID = UUID()
        let extrudeFeature = FeatureID()
        let rotateFeature = FeatureID()
        let bodyID = BodyID()

        func baseSketch(width: Double, depth: Double) -> Sketch {
            rectSketch(id: sketchID, entityID: rectID, min: SIMD2(0, 0), max: SIMD2(width, depth))
        }

        func extrudeNode(height: Double) -> FeatureNode {
            FeatureNode(
                id: extrudeFeature,
                name: "Extrude",
                kind: .extrude(
                    profile: ProfileRef(
                        sketchID: sketchID,
                        entityIDs: [rectID],
                        holeEntityIDs: [],
                        seedPoint: SIMD2(5, 5)
                    ),
                    plane: PlaneRef(source: .sketch(sketchID)),
                    distance: Expr(value: height),
                    symmetric: false,
                    boolean: BooleanIntent(op: .newBody, resolvedTargets: []),
                    extraProfiles: []
                ),
                outputBodyIDs: [bodyID]
            )
        }

        // Initial 10x10x10 extruded block.
        let initialResult = evaluate(FeatureGraph(nodes: [extrudeNode(height: 10)]), sketches: [baseSketch(width: 10, depth: 10)])
        XCTAssertTrue(initialResult.errors.isEmpty, "\(initialResult.errors)")
        let topFace = try topZFaceRef(bodyID: bodyID, producer: extrudeFeature, in: initialResult)

        // Tilt the top (+Z) face by 15 degrees around Y axis through (0, 0, 10).
        let faceGraph = FeatureGraph(nodes: [
            extrudeNode(height: 10),
            FeatureNode(
                id: rotateFeature,
                name: "Rotate Around Axis",
                kind: .rotateAroundAxis(design: RotateAroundAxisDesign(
                    bodies: [],
                    faces: [topFace],
                    edges: [],
                    axisPoint: SIMD3(0, 0, 10),
                    axisDirection: SIMD3(0, 1, 0),
                    angle: Expr(value: 15),
                    copy: false
                )),
                outputBodyIDs: [BodyID()]
            ),
        ])

        let res1 = evaluate(faceGraph, sketches: [baseSketch(width: 10, depth: 10)])
        XCTAssertTrue(res1.errors.isEmpty, "\(res1.errors)")
        let vol1 = MeasureKit.volume(of: try XCTUnwrap(res1.bodies.first { $0.id == bodyID }))
        XCTAssertGreaterThan(vol1, 0)

        // Edit upstream extrude taller & wider (20x15, height 20): topFace re-resolves and replays cleanly.
        let tallerGraph = FeatureGraph(nodes: [extrudeNode(height: 20), faceGraph.nodes[1]])
        let res2 = evaluate(tallerGraph, sketches: [baseSketch(width: 20, depth: 15)])
        XCTAssertTrue(res2.errors.isEmpty, "\(res2.errors)")
        let tallerBody = try XCTUnwrap(res2.bodies.first { $0.id == bodyID })
        let vol2 = MeasureKit.volume(of: tallerBody)
        XCTAssertGreaterThan(vol2, vol1, "taller/wider extruded solid keeps larger volume after tilted face replay")

        // Also verify EdgeRef replay after upstream resize.
        let topEdge = try topFrontEdgeRef(bodyID: bodyID, producer: extrudeFeature, in: initialResult)
        let edgeGraph = FeatureGraph(nodes: [
            extrudeNode(height: 20),
            FeatureNode(
                id: FeatureID(),
                name: "Rotate Around Axis",
                kind: .rotateAroundAxis(design: RotateAroundAxisDesign(
                    bodies: [],
                    faces: [],
                    edges: [topEdge],
                    axisPoint: SIMD3(0, 0, 0),
                    axisDirection: SIMD3(0, 0, 1),
                    angle: Expr(value: 20),
                    copy: false
                )),
                outputBodyIDs: [BodyID()]
            ),
        ])
        let edgeRes = evaluate(edgeGraph, sketches: [baseSketch(width: 20, depth: 15)])
        XCTAssertTrue(edgeRes.errors.isEmpty, "\(edgeRes.errors)")
        let edgeBody = try XCTUnwrap(edgeRes.bodies.first { $0.id == bodyID })
        XCTAssertGreaterThan(MeasureKit.volume(of: edgeBody), 0)
    }

    func testCopyBodyLeavesOriginalAndFollowsUpstreamResize() throws {
        let boxID = BodyID(), copyID = BodyID()
        let boxFeature = FeatureID(), rotateFeature = FeatureID()

        func makeGraph(width: Double) -> FeatureGraph {
            FeatureGraph(nodes: [
                FeatureNode(
                    id: boxFeature,
                    name: "Box",
                    kind: .primitive(spec: .box(width: width, depth: 4, height: 4), placement: .identity),
                    outputBodyIDs: [boxID]
                ),
                FeatureNode(
                    id: rotateFeature,
                    name: "Rotate Around Axis",
                    kind: .rotateAroundAxis(design: RotateAroundAxisDesign(
                        bodies: [BodyRef(producer: boxFeature, bodyID: boxID)],
                        faces: [],
                        edges: [],
                        axisPoint: SIMD3(10, 0, 0),
                        axisDirection: SIMD3(0, 0, 1),
                        angle: Expr(value: 90),
                        copy: true
                    )),
                    outputBodyIDs: [copyID]
                ),
            ])
        }

        let r1 = evaluate(makeGraph(width: 4))
        XCTAssertTrue(r1.errors.isEmpty, "\(r1.errors)")
        XCTAssertEqual(r1.bodies.map(\.id), [boxID, copyID])
        let copy1 = try XCTUnwrap(r1.bodies.first { $0.id == copyID })
        XCTAssertEqual(MeasureKit.volume(of: copy1), 64, accuracy: 1e-4)

        let r2 = evaluate(makeGraph(width: 10))
        XCTAssertTrue(r2.errors.isEmpty, "\(r2.errors)")
        let copy2 = try XCTUnwrap(r2.bodies.first { $0.id == copyID })
        XCTAssertEqual(MeasureKit.volume(of: copy2), 160, accuracy: 1e-4)
    }

    // MARK: 4. Variable-driven angle expression

    func testVariableDrivenAngleExpressionReevaluatesAndDrivesGeometry() throws {
        let boxID = BodyID()
        let boxFeature = FeatureID(), rotateFeature = FeatureID()
        let baseKind = FeatureKind.rotateAroundAxis(design: RotateAroundAxisDesign(
            bodies: [BodyRef(producer: boxFeature, bodyID: boxID)],
            faces: [],
            edges: [],
            axisPoint: .zero,
            axisDirection: SIMD3(0, 0, 1),
            angle: Expr(value: 30, formula: "theta"),
            copy: false
        ))

        XCTAssertEqual(DocumentSession.formulas(of: baseKind), ["theta"])
        XCTAssertNil(DocumentSession.reevaluatedKind(baseKind, with: ["theta": 30]))

        let updatedKind = try XCTUnwrap(DocumentSession.reevaluatedKind(baseKind, with: ["theta": 90]))
        let expectedReplace = try XCTUnwrap(EditorViewModel.kind(
            baseKind,
            replacingExpr: Expr(value: 90, formula: "theta")
        ))
        XCTAssertTrue(EditorViewModel.sameKind(updatedKind, expectedReplace))

        guard case let .rotateAroundAxis(updatedDesign) = updatedKind else {
            return XCTFail("expected .rotateAroundAxis")
        }
        XCTAssertEqual(updatedDesign.angle.value, 90)
        XCTAssertEqual(updatedDesign.angle.formula, "theta")

        let graph = FeatureGraph(nodes: [
            FeatureNode(
                id: boxFeature,
                name: "Box",
                kind: .primitive(spec: .box(width: 4, depth: 2, height: 2), placement: .identity),
                outputBodyIDs: [boxID]
            ),
            FeatureNode(
                id: rotateFeature,
                name: "Rotate Around Axis",
                kind: updatedKind,
                outputBodyIDs: [BodyID()]
            ),
        ])
        let result = evaluate(graph)
        XCTAssertTrue(result.errors.isEmpty, "\(result.errors)")
        let rotatedBody = try XCTUnwrap(result.bodies.first { $0.id == boxID })
        let bounds = EditorViewModel.worldBounds(of: rotatedBody)
        // A 4x2x2 box centered at origin rotated 90° around Z becomes 2x4x2.
        XCTAssertEqual(bounds.max.x - bounds.min.x, 2, accuracy: 1e-4)
        XCTAssertEqual(bounds.max.y - bounds.min.y, 4, accuracy: 1e-4)

        // Missing variable errors formula to 0 while keeping formula intact.
        let clearedKind = try XCTUnwrap(DocumentSession.reevaluatedKind(updatedKind, with: [:]))
        guard case let .rotateAroundAxis(clearedDesign) = clearedKind else {
            return XCTFail("expected .rotateAroundAxis")
        }
        XCTAssertEqual(clearedDesign.angle.value, 0)
        XCTAssertEqual(clearedDesign.angle.formula, "theta")
    }

    // MARK: 5. Missing face or edge on replay yields a step error (not silent skip)

    func testMissingFaceOrEdgeOnReplayYieldsStepError() throws {
        let boxID = BodyID()
        let boxFeature = FeatureID(), rotateFeature = FeatureID()
        let boxNode = FeatureNode(
            id: boxFeature,
            name: "Box",
            kind: .primitive(spec: .box(width: 10, depth: 10, height: 10), placement: .identity),
            outputBodyIDs: [boxID]
        )

        // Missing face (cylindrical kind cannot match a box's planar faces).
        let bogusFace = FaceRef(
            body: BodyRef(producer: boxFeature, bodyID: boxID),
            creator: boxFeature,
            role: .cylinderSide,
            signature: FaceSignature(
                kind: .cylindrical(radius: 99),
                normal: SIMD3(0, 0, 1),
                centroid: SIMD3(500, 500, 500),
                area: 1,
                planeOffset: 0
            )
        )
        let missingFaceGraph = FeatureGraph(nodes: [
            boxNode,
            FeatureNode(
                id: rotateFeature,
                name: "Rotate Around Axis",
                kind: .rotateAroundAxis(design: RotateAroundAxisDesign(
                    bodies: [],
                    faces: [bogusFace],
                    edges: [],
                    axisPoint: .zero,
                    axisDirection: SIMD3(0, 1, 0),
                    angle: Expr(value: 15),
                    copy: false
                )),
                outputBodyIDs: [BodyID()]
            ),
        ])
        let faceRes = evaluate(missingFaceGraph)
        guard case .brokenRef? = faceRes.errors[rotateFeature] else {
            return XCTFail("expected .brokenRef for missing face, got \(String(describing: faceRes.errors[rotateFeature]))")
        }

        // Missing edge (impossible normal pair + far midpoint cannot match box edges).
        let bogusEdge = EdgeRef(
            body: BodyRef(producer: boxFeature, bodyID: boxID),
            signature: EdgeSignature(
                midpoint: SIMD3(999, 999, 999),
                direction: SIMD3(1, 0, 0),
                length: 1000,
                normalA: SIMD3(0, 0, 1),
                normalB: SIMD3(0, 0, -1)
            )
        )
        let missingEdgeGraph = FeatureGraph(nodes: [
            boxNode,
            FeatureNode(
                id: rotateFeature,
                name: "Rotate Around Axis",
                kind: .rotateAroundAxis(design: RotateAroundAxisDesign(
                    bodies: [],
                    faces: [],
                    edges: [bogusEdge],
                    axisPoint: .zero,
                    axisDirection: SIMD3(0, 0, 1),
                    angle: Expr(value: 15),
                    copy: false
                )),
                outputBodyIDs: [BodyID()]
            ),
        ])
        let edgeRes = evaluate(missingEdgeGraph)
        guard case .brokenRef? = edgeRes.errors[rotateFeature] else {
            return XCTFail("expected .brokenRef for missing edge, got \(String(describing: edgeRes.errors[rotateFeature]))")
        }

        // Missing body yields .brokenRef.
        let missingBodyGraph = FeatureGraph(nodes: [
            FeatureNode(
                id: rotateFeature,
                name: "Rotate Around Axis",
                kind: .rotateAroundAxis(design: RotateAroundAxisDesign(
                    bodies: [BodyRef(producer: FeatureID(), bodyID: BodyID())],
                    faces: [],
                    edges: [],
                    axisPoint: .zero,
                    axisDirection: SIMD3(0, 0, 1),
                    angle: Expr(value: 45),
                    copy: false
                )),
                outputBodyIDs: [BodyID()]
            ),
        ])
        let bodyRes = evaluate(missingBodyGraph)
        guard case .brokenRef? = bodyRes.errors[rotateFeature] else {
            return XCTFail("expected .brokenRef for missing body, got \(String(describing: bodyRes.errors[rotateFeature]))")
        }
    }

    // MARK: 6. AgentExec validation for feature.rotateAroundAxis

    func testAgentExecValidationForRotateAroundAxis() throws {
        func parse(_ json: String) -> Result<AgentExecOp, AgentExecError> {
            let data = Data(json.utf8)
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            return AgentExec.parse(obj)
        }

        let b1 = UUID().uuidString
        let b2 = UUID().uuidString

        let ok = parse(#"""
        {"op":"feature.rotateAroundAxis","args":{"bodyIDs":["\#(b1)"],"faces":[{"bodyID":"\#(b2)","index":3}],"edges":[{"bodyID":"\#(b2)","index":2}],"axisPoint":[1,2,3],"axisDirection":[0,2,0],"angleDegrees":45,"copy":false}}
        """#)
        guard case let .success(.rotateAroundAxis(bodyIDs, faces, edges, axisPoint, axisDirection, angleDegrees, copy)) = ok else {
            return XCTFail("expected valid parse, got \(ok)")
        }
        XCTAssertEqual(bodyIDs.map(\.raw.uuidString), [b1])
        XCTAssertEqual(faces, [RotateAroundAxisTarget(bodyID: BodyID(raw: UUID(uuidString: b2)!), index: 3)])
        XCTAssertEqual(edges, [RotateAroundAxisTarget(bodyID: BodyID(raw: UUID(uuidString: b2)!), index: 2)])
        XCTAssertEqual(axisPoint, SIMD3(1, 2, 3))
        XCTAssertEqual(simd_distance(axisDirection, SIMD3(0, 1, 0)), 0, accuracy: 1e-12)
        XCTAssertEqual(angleDegrees, 45)
        XCTAssertFalse(copy)

        // Validation error codes
        func errCode(_ json: String) -> String? {
            if case let .failure(e) = parse(json) { return e.code }
            return nil
        }

        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"axisDirection":[0,0,1],"angleDegrees":45}}"#),
                       "missing_targets")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"faces":[{"bodyID":"\#(b1)","index":1}],"axisDirection":[0,0,1],"angleDegrees":45,"copy":true}}"#),
                       "copy_requires_bodies_only")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"bodyIDs":["\#(b1)"],"angleDegrees":45}}"#),
                       "missing_axisDirection")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"bodyIDs":["\#(b1)"],"axisDirection":[0,0,0],"angleDegrees":45}}"#),
                       "degenerate_axis")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"bodyIDs":["\#(b1)"],"axisDirection":[0,0,1]}}"#),
                       "missing_angleDegrees")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"bodyIDs":["\#(b1)"],"axisDirection":[0,0,1],"angleDegrees":0}}"#),
                       "zero_angle")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"bodyIDs":["\#(b1)"],"axisDirection":[0,0,1],"angleDegrees":360}}"#),
                       "zero_angle")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"bodyIDs":["\#(b1)"],"axisDirection":[0,0,1],"angleDegrees":720}}"#),
                       "angle_out_of_range")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"faces":[{"bodyID":"\#(b1)","index":0}],"axisDirection":[0,0,1],"angleDegrees":15}}"#),
                       "bad_index")
        XCTAssertEqual(errCode(#"{"op":"feature.rotateAroundAxis","args":{"bodyIDs":["not-a-uuid"],"axisDirection":[0,0,1],"angleDegrees":15}}"#),
                       "bad_uuid")
    }

    // MARK: 7. History rows & glyphs

    func testHistoryRowMetadataAndGlyph() {
        let bodyRef = BodyRef(producer: FeatureID(), bodyID: BodyID())
        let kind = FeatureKind.rotateAroundAxis(design: RotateAroundAxisDesign(
            bodies: [bodyRef],
            faces: [],
            edges: [],
            axisPoint: SIMD3(1, 2, 3),
            axisDirection: SIMD3(0, 1, 0),
            angle: Expr(value: 22.5),
            copy: true
        ))

        XCTAssertEqual(EditorViewModel.kindLabel(kind), "Rotate Around Axis")
        XCTAssertEqual(EditorViewModel.historyValueText(kind, unit: .millimeters), "22.5°")
        XCTAssertEqual(
            EditorViewModel.historyDetail(kind, sketchName: { _ in nil }, bodyName: { $0 == bodyRef.bodyID ? "Arm" : nil }),
            "Arm"
        )
        XCTAssertTrue(EditorViewModel.reopensInTool(kind))
        XCTAssertTrue(EditorViewModel.toolRepicksReferences(kind))
        XCTAssertEqual(ToolGlyphs.glyph(for: kind), .system(ToolGlyphs.rotate))
    }
}
