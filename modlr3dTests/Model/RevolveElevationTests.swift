//
//  RevolveElevationTests.swift
//  modlr3dTests
//
//  Revolve with elevation (a coil) as a document feature: evaluation through
//  the guard and the kernel, persistence of the optional `elevation`, the
//  variable, merge and profile carry-through, and the agent path.
//

import XCTest
import simd
import Euclid
import SwiftData
@testable import modlr3d

final class RevolveElevationTests: XCTestCase {

    private final class RevisionSource {
        private var value: UInt64 = 0
        func next() -> UInt64 { value += 1; return value }
    }

    /// Vertical sketch: (u, v) is world (u, v, 0). The axis is sketch v
    /// through the origin (world +Y).
    private let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
    private let axis = AxisRef(source: .explicit(RevolveAxis(point: .zero, direction: SIMD2(0, 1))))
    private let newBody = BooleanIntent(op: .newBody, resolvedTargets: [])

    private struct Section {
        let sketch: Sketch
        let profile: ProfileRef
        let area: Double
        let centroidRadius: Double
    }

    private func circleSection(radius: Double = 2, at center: SIMD2<Double> = SIMD2(10, 0)) -> Section {
        let id = SketchID(), circle = UUID()
        return Section(
            sketch: Sketch(id: id, name: "S", plane: plane,
                           entities: [.circle(id: circle, center: center, radius: radius)]),
            profile: ProfileRef(sketchID: id, entityIDs: [circle], holeEntityIDs: [], seedPoint: center),
            area: .pi * radius * radius, centroidRadius: center.x)
    }

    /// 8 x 8 square centred at radius 10 with a radius-2 round hole.
    private func holedSection() -> Section {
        let id = SketchID(), rect = UUID(), hole = UUID()
        return Section(
            sketch: Sketch(id: id, name: "S", plane: plane, entities: [
                .rect(id: rect, min: SIMD2(6, -4), max: SIMD2(14, 4)),
                .circle(id: hole, center: SIMD2(10, 0), radius: 2),
            ]),
            profile: ProfileRef(sketchID: id, entityIDs: [rect], holeEntityIDs: [[hole]],
                                seedPoint: SIMD2(7, 3)),
            area: 64 - 4 * .pi, centroidRadius: 10)
    }

    private func touchingSection() -> Section {
        let id = SketchID(), rect = UUID()
        return Section(
            sketch: Sketch(id: id, name: "S", plane: plane,
                           entities: [.rect(id: rect, min: SIMD2(0, -2), max: SIMD2(4, 2))]),
            profile: ProfileRef(sketchID: id, entityIDs: [rect], holeEntityIDs: [], seedPoint: SIMD2(2, 0)),
            area: 16, centroidRadius: 2)
    }

    private func revolveKind(_ s: Section, angle: Double, elevation: Expr?) -> FeatureKind {
        .revolve(profile: s.profile, plane: PlaneRef(source: .sketch(s.sketch.id)), axis: axis,
                 angle: Expr(value: angle), boolean: newBody, elevation: elevation)
    }

    private func evaluate(_ s: Section, angle: Double, elevation: Expr?)
        -> (result: EvalResult, feature: FeatureID, body: BodyID) {
        let feature = FeatureID(), body = BodyID()
        let graph = FeatureGraph(nodes: [
            FeatureNode(id: feature, name: "Revolve",
                        kind: revolveKind(s, angle: angle, elevation: elevation),
                        outputBodyIDs: [body]),
        ])
        let result = graph.evaluate(sketches: [s.sketch], planes: [],
                                    naming: SignatureNaming(), nextRevision: RevisionSource().next)
        return (result, feature, body)
    }

    // MARK: Evaluation

    func testCoilNodeBuildsAnExactNamedSolid() throws {
        for s in [circleSection(), holedSection()] {
            for (angle, elevation) in [(720.0, 24.0), (-720, 24), (720, -24), (-900, -30), (90, 3)] {
                let label = "area \(s.area) \(angle)° \(elevation) mm"
                let (result, feature, bodyID) = evaluate(s, angle: angle, elevation: Expr(value: elevation))
                XCTAssertNil(result.errors[feature], "\(label): \(result.errors)")
                let body = try XCTUnwrap(result.bodies.first { $0.id == bodyID }, label)
                let brep = try XCTUnwrap(body.brep, "\(label): the coil carries its exact solid")
                // Pappus for a screw: the lift does not change the volume.
                let expected = s.area * 2 * .pi * s.centroidRadius * abs(angle) / 360
                XCTAssertEqual(OCCTKernel.volume(brep), expected, accuracy: expected * 1e-3, label)
                let faceCount = OCCTKernel.faceInfo(brep).count
                let names = try XCTUnwrap(result.kernelNames[bodyID], "\(label): names recorded")
                XCTAssertEqual(names.count, faceCount, "\(label): every kernel face named")
                XCTAssertEqual(Set(names.values).count, faceCount, "\(label): no shared names")
                // The render mesh climbs by the elevation too.
                let ys = body.render.positions.map { Double($0.y) }
                let rise = (ys.max() ?? 0) - (ys.min() ?? 0)
                let sectionHeight = s.area > 20 ? 8.0 : 4.0
                XCTAssertEqual(rise, abs(elevation) + sectionHeight, accuracy: 0.05, label)
            }
        }
    }

    func testRefusedCoilsLeaveNoBodyAndCarryTheMessage() {
        let overlap = evaluate(circleSection(), angle: 720, elevation: Expr(value: 6))
        XCTAssertEqual(overlap.result.errors[overlap.feature],
                       .kernelFailure(RevolveValidity.message(.selfOverlap)!))
        XCTAssertTrue(overlap.result.bodies.isEmpty)

        let touching = evaluate(touchingSection(), angle: 720, elevation: Expr(value: 20))
        XCTAssertEqual(touching.result.errors[touching.feature],
                       .kernelFailure(RevolveValidity.message(.touchesAxis)!))
        XCTAssertTrue(touching.result.bodies.isEmpty)

        let many = evaluate(circleSection(), angle: 1e300, elevation: Expr(value: 20))
        XCTAssertEqual(many.result.errors[many.feature],
                       .kernelFailure(RevolveValidity.message(.tooManyTurns)!))

        let flatTooFar = evaluate(circleSection(), angle: 720, elevation: Expr(value: 0))
        XCTAssertEqual(flatTooFar.result.errors[flatTooFar.feature],
                       .kernelFailure(RevolveValidity.message(.tooMuchTurnWithoutElevation)!))
    }

    // No known real input makes OCCT refuse a flat revolve whose mesh is
    // non-empty, so the decision is tested directly as a value.
    func testRevolveFailureDecision() throws {
        let s = circleSection()
        let outer = try XCTUnwrap(ProfileDetector.profiles(at: SIMD2(10, 0), in: s.sketch).first)
        let ax = RevolveAxis(point: .zero, direction: SIMD2(0, 1))
        let mesh = KernelOps.revolve(profile: outer, in: plane, axis: ax, angle: 90)
        XCTAssertFalse(mesh.polygons.isEmpty)
        let brep = try XCTUnwrap(OCCTKernel.revolveSolid(
            outer: outer, holes: [], plane: plane, axisOrigin: .zero,
            axisDirection: SIMD3(0, 1, 0), angleRadians: .pi / 2))
        XCTAssertNil(FeatureGraph.revolveFailure(mesh: mesh, brep: brep))
        XCTAssertEqual(FeatureGraph.revolveFailure(mesh: Euclid.Mesh([]), brep: nil), .emptyGeometry)
        XCTAssertEqual(FeatureGraph.revolveFailure(mesh: mesh, brep: nil),
                       .kernelFailure(L("The revolved body wouldn't be valid.")))
    }

    func testAFlatRevolveCrossingTheAxisIsEmpty() {
        let id = SketchID(), rect = UUID()
        let crossing = Section(
            sketch: Sketch(id: id, name: "S", plane: plane,
                           entities: [.rect(id: rect, min: SIMD2(-2, -2), max: SIMD2(4, 2))]),
            profile: ProfileRef(sketchID: id, entityIDs: [rect], holeEntityIDs: [], seedPoint: SIMD2(1, 0)),
            area: 24, centroidRadius: 1)
        let flat = evaluate(crossing, angle: 90, elevation: nil)
        XCTAssertEqual(flat.result.errors[flat.feature], .emptyGeometry)
        XCTAssertTrue(flat.result.bodies.isEmpty)
        let zero = evaluate(crossing, angle: 90, elevation: Expr(value: 0))
        XCTAssertEqual(zero.result.errors[zero.feature], .emptyGeometry)
        XCTAssertTrue(zero.result.bodies.isEmpty)
    }

    func testNoElevationAndZeroElevationBuildTheFlatRevolve() throws {
        let s = holedSection()
        let expected = s.area * 2 * .pi * s.centroidRadius / 4
        var volumes: [Double] = []
        var renders: [Int] = []
        for elevation in [nil, Expr(value: 0)] as [Expr?] {
            let (result, feature, bodyID) = evaluate(s, angle: 90, elevation: elevation)
            XCTAssertNil(result.errors[feature], "\(result.errors)")
            let body = try XCTUnwrap(result.bodies.first { $0.id == bodyID })
            volumes.append(OCCTKernel.volume(try XCTUnwrap(body.brep)))
            renders.append(body.render.positions.count)
            XCTAssertFalse(result.kernelNames[bodyID]?.isEmpty ?? true)
        }
        XCTAssertEqual(volumes[0], expected, accuracy: expected * 1e-6)
        XCTAssertEqual(volumes[1], volumes[0], accuracy: expected * 1e-9)
        XCTAssertEqual(renders[0], renders[1], "the same mesh either way")
        // A flat revolve touching the axis still builds, as before.
        let touching = evaluate(touchingSection(), angle: 360, elevation: nil)
        XCTAssertNil(touching.result.errors[touching.feature])
    }

    // MARK: Persistence

    func testAFileWithoutElevationDecodesAsFlatAndEvaluates() throws {
        let s = circleSection()
        let flat = revolveKind(s, angle: 180, elevation: nil)
        let data = try JSONEncoder().encode(flat)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\"revolve\""))
        XCTAssertFalse(json.contains("elevation"), "a flat revolve writes no elevation key")
        // The old shape, written by hand: the five keys a revolve always had.
        let old = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let inner = try XCTUnwrap(old["revolve"] as? [String: Any])
        XCTAssertEqual(Set(inner.keys), ["profile", "plane", "axis", "angle", "boolean"])
        let handWritten = try JSONSerialization.data(withJSONObject: ["revolve": inner])
        let decoded = try JSONDecoder().decode(FeatureKind.self, from: handWritten)
        guard case let .revolve(_, _, _, angle, _, elevation) = decoded else { return XCTFail("a revolve") }
        XCTAssertNil(elevation)
        XCTAssertEqual(angle.value, 180)

        let feature = FeatureID(), body = BodyID()
        let result = FeatureGraph(nodes: [FeatureNode(id: feature, name: "R", kind: decoded,
                                                      outputBodyIDs: [body])])
            .evaluate(sketches: [s.sketch], planes: [], naming: SignatureNaming(),
                      nextRevision: RevisionSource().next)
        XCTAssertNil(result.errors[feature])
        XCTAssertNotNil(result.bodies.first { $0.id == body })
    }

    func testAnElevatedRevolveRoundTrips() throws {
        let kind = revolveKind(circleSection(), angle: 1800, elevation: Expr(value: -60, formula: "lift"))
        let back = try JSONDecoder().decode(FeatureKind.self, from: JSONEncoder().encode(kind))
        guard case let .revolve(_, _, _, angle, _, elevation) = back else { return XCTFail("a revolve") }
        XCTAssertEqual(angle.value, 1800)
        XCTAssertEqual(elevation, Expr(value: -60, formula: "lift"))
    }

    // MARK: Variables

    @MainActor func testVariablesDriveAngleAndElevation() throws {
        let s = circleSection()
        let both = FeatureKind.revolve(profile: s.profile, plane: PlaneRef(source: .sketch(s.sketch.id)),
                                       axis: axis, angle: Expr(value: 720, formula: "turns*360"),
                                       boolean: newBody, elevation: Expr(value: 20, formula: "lift"))
        XCTAssertEqual(DocumentSession.formulas(of: both), ["turns*360", "lift"])
        guard case let .revolve(_, _, _, a, _, e)? = DocumentSession.reevaluatedKind(
            both, with: ["turns": 3, "lift": 40]) else { return XCTFail("both changed") }
        XCTAssertEqual(a, Expr(value: 1080, formula: "turns*360"))
        XCTAssertEqual(e, Expr(value: 40, formula: "lift"))

        // Only the elevation changes: the angle rides along.
        guard case let .revolve(_, _, _, a2, _, e2)? = DocumentSession.reevaluatedKind(
            both, with: ["turns": 2, "lift": 50]) else { return XCTFail("elevation changed") }
        XCTAssertEqual(a2, Expr(value: 720, formula: "turns*360"))
        XCTAssertEqual(e2?.value, 50)
        XCTAssertNil(DocumentSession.reevaluatedKind(both, with: ["turns": 2, "lift": 20]), "nothing changed")

        let plain = revolveKind(s, angle: 90, elevation: Expr(value: 5))
        XCTAssertEqual(DocumentSession.formulas(of: plain), [])
        XCTAssertNil(DocumentSession.reevaluatedKind(plain, with: ["lift": 1]))
        XCTAssertEqual(DocumentSession.formulas(of: revolveKind(s, angle: 90, elevation: nil)), [])
    }

    // MARK: Merges carry the elevation

    func testProjectInsertKeepsTheElevation() throws {
        let s = circleSection()
        var guest = DesignDocument()
        guest.sketches = [s.sketch]
        guest.features.nodes = [FeatureNode(name: "Coil", kind: revolveKind(s, angle: 720, elevation: Expr(value: 24)),
                                            outputBodyIDs: [BodyID()])]
        let inserted = ProjectMergeKit.insert(guest, into: DesignDocument(), translation: SIMD3(5, 0, 0))
        guard case let .revolve(_, _, _, angle, _, elevation)? = inserted.document.features.nodes.last?.kind else {
            return XCTFail("a revolve")
        }
        XCTAssertEqual(angle.value, 720)
        XCTAssertEqual(elevation, Expr(value: 24))
    }

    func testSketchMergeKeepsTheElevation() throws {
        let s = circleSection()
        let graph = FeatureGraph(nodes: [FeatureNode(name: "Coil",
                                                     kind: revolveKind(s, angle: 720, elevation: Expr(value: 24)),
                                                     outputBodyIDs: [BodyID()])])
        let target = Sketch(name: "T", plane: plane)
        let merged = try SketchMerge.merge([s.sketch], into: target, features: graph).get()
        guard case let .revolve(profile, _, _, _, _, elevation)? = merged.features.nodes.first?.kind else {
            return XCTFail("a revolve")
        }
        XCTAssertEqual(profile.sketchID, target.id, "re-pointed at the target")
        XCTAssertEqual(elevation, Expr(value: 24))
    }
}

// MARK: - Agent

final class RevolveElevationAgentParseTests: XCTestCase {
    private let sketch = UUID().uuidString

    private func parse(_ extra: [String: Any]) -> Result<AgentExecOp, AgentExecError> {
        var args: [String: Any] = ["sketchID": sketch, "seedPoint": [10.0, 0], "axisPoint": [0.0, 0],
                                   "axisDirection": [0.0, 1]]
        args.merge(extra) { $1 }
        return AgentExec.parse(["op": "feature.revolve", "args": args])
    }

    private func code(_ extra: [String: Any]) -> String? {
        if case .failure(let e) = parse(extra) { return e.code }
        return nil
    }

    func testElevationDefaultsToZeroAndIsCarried() {
        guard case let .success(.revolve(_, _, _, angle, _, _, elevation)) = parse([:]) else {
            return XCTFail("parses")
        }
        XCTAssertEqual(angle, 360)
        XCTAssertEqual(elevation, 0)
        guard case let .success(.revolve(_, _, _, a, _, _, e)) = parse(["angleDegrees": -1800, "elevation": -50])
        else { return XCTFail("parses") }
        XCTAssertEqual(a, -1800)
        XCTAssertEqual(e, -50)
    }

    func testMoreThanATurnNeedsElevation() {
        XCTAssertEqual(code(["angleDegrees": 720]), "angle_out_of_range")
        XCTAssertEqual(code(["angleDegrees": 720, "elevation": 0]), "angle_out_of_range")
        if case .failure(let e) = parse(["angleDegrees": 720]) {
            XCTAssertTrue(e.message.contains("elevation"), e.message)
        }
        XCTAssertNil(code(["angleDegrees": 720, "elevation": 30]))
        XCTAssertNil(code(["angleDegrees": 36_000, "elevation": 30]))
        XCTAssertEqual(code(["angleDegrees": 36_001, "elevation": 30]), "angle_out_of_range")
        XCTAssertEqual(code(["angleDegrees": 1e300, "elevation": 30]), "angle_out_of_range")
    }

    func testNonFiniteElevationIsRefused() {
        XCTAssertEqual(code(["elevation": NSNumber(value: Double.infinity)]), "non_finite")
        XCTAssertEqual(code(["elevation": NSNumber(value: Double.nan)]), "non_finite")
        XCTAssertEqual(code(["elevation": "high"]), "missing_elevation")
    }
}

/// Through the live bridge: a refused coil is recorded but answers
/// `failed: true` with the validity message; a good one builds.
@MainActor
final class RevolveElevationAgentBridgeTests: XCTestCase {
    nonisolated(unsafe) static var retained: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Coil Agent Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func json(_ response: AgentResponse) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }

    func testARefusedCoilAnswersFailedWithTheValidityMessage() async throws {
        let vm = try makeViewModel()
        let bridge = AgentBridge.shared
        bridge.register(vm, documentName: "Coil Agent Test")
        defer { bridge.unregister(vm) }

        let plane = SketchPlane(origin: .zero, xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0))
        let created = try json(await bridge.handle(.exec(.createSketch(name: "S", plane: plane))))
        let sketchID = SketchID(raw: try XCTUnwrap(UUID(uuidString: try XCTUnwrap(created["sketchID"] as? String))))
        _ = await bridge.handle(.exec(.addEntities(
            sketch: sketchID, entities: [.circle(id: UUID(), center: SIMD2(10, 0), radius: 2)],
            constructionIndices: [])))
        let axis = RevolveAxis(point: .zero, direction: SIMD2(0, 1))

        let refused = try json(await bridge.handle(.exec(.revolve(
            sketch: sketchID, seed: SIMD2(10, 0), axis: axis, angleDegrees: 720,
            boolean: .newBody, targets: [], elevation: 6))))
        XCTAssertEqual(refused["failed"] as? Bool, true, "\(refused)")
        let message = refused["message"] as? String ?? ""
        XCTAssertTrue(message.contains(RevolveValidity.message(.selfOverlap)!), message)

        let built = try json(await bridge.handle(.exec(.revolve(
            sketch: sketchID, seed: SIMD2(10, 0), axis: axis, angleDegrees: 720,
            boolean: .newBody, targets: [], elevation: 24))))
        XCTAssertNil(built["failed"], "\(built)")
        XCTAssertEqual((built["producedBodyIDs"] as? [Any])?.count, 1, "\(built)")
        guard case let .revolve(_, _, _, _, _, elevation)? = vm.session.document.features.nodes.last?.kind else {
            return XCTFail("a revolve recorded")
        }
        XCTAssertEqual(elevation, Expr(value: 24))
    }
}
