//
//  LoftAgentTests.swift
//  modlr3dTests
//
//  `feature.loft` over the assistant channel: its settings and face
//  sections parse, bad values name their argument, a face section builds,
//  and a mesh result answers with its warning rather than `failed`.
//

import SwiftData
import XCTest
import simd
@testable import modlr3d

final class LoftAgentParseTests: XCTestCase {
    private let a = UUID().uuidString, b = UUID().uuidString, body = UUID().uuidString

    private func parse(_ extra: [String: Any], sections: [[String: Any]]? = nil) -> Result<AgentExecOp, AgentExecError> {
        var args: [String: Any] = ["sections": sections ?? [
            ["sketchID": a, "seedPoint": [0.0, 0]], ["sketchID": b, "seedPoint": [1.0, 1]],
        ]]
        args.merge(extra) { $1 }
        return AgentExec.parse(["op": "feature.loft", "args": args])
    }

    private func failure(_ extra: [String: Any], sections: [[String: Any]]? = nil) -> AgentExecError? {
        if case .failure(let e) = parse(extra, sections: sections) { return e }
        return nil
    }

    func testSettingsAndAFaceSectionParse() {
        let sections: [[String: Any]] = [
            ["body": body, "face": 3], ["sketchID": a, "seedPoint": [0.0, 0]], ["body": body, "face": [5]],
        ]
        guard case let .success(.loft(parsed, _, _, periodic, start, end)) = parse([
            "periodic": true, "startContinuity": "G1", "endContinuity": "normal",
            "startMagnitude": 2.5, "endMagnitude": 0.1,
        ], sections: sections) else { return XCTFail("parses") }
        let bodyID = BodyID(raw: UUID(uuidString: body)!)
        XCTAssertEqual(parsed, [.face(body: bodyID, face: 3),
                                .profile(sketch: SketchID(raw: UUID(uuidString: a)!), seed: .zero),
                                .face(body: bodyID, face: 5)])
        XCTAssertTrue(periodic)
        XCTAssertEqual(start, LoftEnd(continuity: .tangent, magnitude: Expr(value: 2.5)))
        XCTAssertEqual(end, LoftEnd(continuity: .normal, magnitude: Expr(value: 0.1)))

        guard case let .success(.loft(_, _, _, p, s, e)) = parse(["startContinuity": "G0"]) else {
            return XCTFail("parses")
        }
        XCTAssertFalse(p)
        XCTAssertEqual(s, LoftEnd())
        XCTAssertEqual(e, LoftEnd())
    }

    func testBadValuesNameTheirArgument() {
        let cases: [([String: Any], String, String)] = [
            (["periodic": "yes"], "bad_periodic", "periodic"),
            (["periodic": true], "periodic_needs_three", "periodic"),
            (["startContinuity": "G2"], "bad_startContinuity", "startContinuity"),
            (["endContinuity": 1], "bad_endContinuity", "endContinuity"),
            (["startMagnitude": 0.05], "startMagnitude_out_of_range", "startMagnitude"),
            (["endMagnitude": 11], "endMagnitude_out_of_range", "endMagnitude"),
            (["endMagnitude": "big"], "missing_endMagnitude", "endMagnitude"),
        ]
        for (extra, code, name) in cases {
            let error = failure(extra)
            XCTAssertEqual(error?.code, code, "\(extra)")
            XCTAssertTrue(error?.message.contains(name) ?? false, "\(extra): \(String(describing: error))")
        }
        let noBody = failure([:], sections: [["face": 3], ["sketchID": a, "seedPoint": [0.0, 0]]])
        XCTAssertEqual(noBody?.code, "missing_body")
        XCTAssertTrue(noBody?.message.hasPrefix("sections[0]") ?? false)
        XCTAssertEqual(failure([:], sections: [["body": body, "face": 0], ["sketchID": a, "seedPoint": [0.0, 0]]])?.code,
                       "bad_index")
        XCTAssertEqual(failure([:], sections: [["body": body, "face": [1, 2]], ["sketchID": a, "seedPoint": [0.0, 0]]])?.code,
                       "one_face_only")
    }
}

/// Through the live bridge.
@MainActor
final class LoftAgentBridgeTests: XCTestCase {
    nonisolated(unsafe) static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        LoftSolidKit.debugForceKernelFailure = false
        #endif
        super.tearDown()
    }

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Loft Agent Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func json(_ response: AgentResponse) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    /// A 4 x 4 square sketch at height `y` over x `u`…`u + 4`.
    private func square(_ bridge: AgentBridge, y: Double, u: Double = 0) async throws -> SketchID {
        let created = try json(await bridge.handle(.exec(.createSketch(name: "S", plane: .offsetGround(y: y)))))
        let id = SketchID(raw: try XCTUnwrap(UUID(uuidString: try XCTUnwrap(created["sketchID"] as? String))))
        _ = await bridge.handle(.exec(.addEntities(
            sketch: id, entities: [.rect(id: UUID(), min: SIMD2(u, 0), max: SIMD2(u + 4, 4))],
            constructionIndices: [])))
        return id
    }

    /// Unnamed sketches are numbered like hand-made ones, never all "Sketch".
    func testUnnamedSketchesAreNumbered() async throws {
        let vm = try makeViewModel()
        let bridge = AgentBridge.shared
        bridge.register(vm, documentName: "Loft Agent Test")
        defer { bridge.unregister(vm) }
        for name in [nil, nil, "Side"] as [String?] {
            _ = await bridge.handle(.exec(.createSketch(name: name, plane: .ground)))
        }
        XCTAssertEqual(vm.session.document.sketches.map(\.name), ["Sketch 1", "Sketch 2", "Side"])
    }

    func testAFaceSectionBuildsAnExactDesignedLoft() async throws {
        let vm = try makeViewModel()
        let bridge = AgentBridge.shared
        bridge.register(vm, documentName: "Loft Agent Test")
        defer { bridge.unregister(vm) }

        let box = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(2, -4, -2)
        await vm.session.recordAndRebuild([FeatureNode(
            name: "Box", kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: placement),
            outputBodyIDs: [box])], title: "Box").landed()
        let brep = try XCTUnwrap(vm.session.document.body(with: box)?.brep)
        let top = try XCTUnwrap(OCCTKernel.faceInfo(brep).first { $0.normal.y > 0.99 }?.index)
        let sketch = try await square(bridge, y: 10)

        let reply = try json(await bridge.handle(.exec(.loft(
            sections: [.face(body: box, face: top), .profile(sketch: sketch, seed: SIMD2(2, 2))],
            boolean: .newBody, targets: [], periodic: false, start: LoftEnd(), end: LoftEnd()))))
        XCTAssertNil(reply["failed"], "\(reply)")
        XCTAssertNil(reply["warning"], "exact: nothing to warn about")
        let produced = try XCTUnwrap((reply["producedBodyIDs"] as? [String])?.first)
        let loft = try XCTUnwrap(vm.session.document.body(with: BodyID(raw: try XCTUnwrap(UUID(uuidString: produced)))))
        XCTAssertEqual(OCCTKernel.volume(try XCTUnwrap(loft.brep)), 160, accuracy: 0.05)
        guard case let .loft(_, _, design?)? = vm.session.document.features.nodes.last?.kind else {
            return XCTFail("a designed loft is recorded")
        }
        XCTAssertNotNil(design.sections[0].faceRef)
        XCTAssertNotNil(design.sections[1].profileRef)
    }

    #if DEBUG
    func testAMeshResultAnswersWithItsWarningNotFailed() async throws {
        let vm = try makeViewModel()
        let bridge = AgentBridge.shared
        bridge.register(vm, documentName: "Loft Agent Test")
        defer { bridge.unregister(vm) }
        let a = try await square(bridge, y: 0)
        let b = try await square(bridge, y: 10)

        LoftSolidKit.debugForceKernelFailure = true
        let reply = try json(await bridge.handle(.exec(.loft(
            sections: [.profile(sketch: a, seed: SIMD2(2, 2)), .profile(sketch: b, seed: SIMD2(2, 2))],
            boolean: .newBody, targets: [], periodic: false, start: LoftEnd(), end: LoftEnd()))))
        XCTAssertNil(reply["failed"], "\(reply)")
        XCTAssertEqual(reply["warning"] as? String, LoftSolidKit.meshFallbackWarning)
        XCTAssertEqual((reply["producedBodyIDs"] as? [Any])?.count, 1)

        let state = try json(await bridge.handle(.state))
        let warnings = try XCTUnwrap(state["evalWarnings"] as? [[String: String]])
        XCTAssertEqual(warnings.first?["warning"], LoftSolidKit.meshFallbackWarning)
        XCTAssertEqual(warnings.first?["featureID"], reply["featureID"] as? String)
    }
    #endif
}
