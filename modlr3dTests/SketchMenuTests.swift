//
//  SketchMenuTests.swift
//  modlr3dTests
//
//  The sketch rail's Sketch button and its menu: frame mapping between
//  coplanar sketches, Merge Sketches (world positions, constraints and
//  dependent features preserved, one undo step), Move to Plane, New Sketch
//  Here and Rename.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

// MARK: - Pure: frame map + merge

final class SketchFrameMapTests: XCTestCase {
    /// Coplanar with the ground, facing up, turned a quarter and shifted.
    static let turned = SketchPlane(origin: SIMD3(5, 0, 3), xAxis: SIMD3(0, 0, -1), yAxis: SIMD3(-1, 0, 0))
    /// Coplanar with the ground but facing down (opposite normal).
    static let flipped = SketchPlane(origin: SIMD3(-2, 0, 1), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, 1))

    private func assertWorld(_ a: SIMD3<Double>, _ b: SIMD3<Double>, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThan(simd_distance(a, b), 1e-9, "\(a) vs \(b)", file: file, line: line)
    }

    func testFrameMapPreservesWorldPointsForTurnedAndFlippedFrames() throws {
        for source in [Self.turned, Self.flipped] {
            let map = try XCTUnwrap(SketchTransform.frameMap(from: source, to: .ground))
            for p in [SIMD2(0.0, 0), SIMD2(1.5, -2), SIMD2(-3, 4)] {
                assertWorld(SketchPlane.ground.toWorld(map.point(p)), source.toWorld(p))
            }
        }
        XCTAssertFalse(try XCTUnwrap(SketchTransform.frameMap(from: Self.turned, to: .ground)).mirrored)
        XCTAssertTrue(try XCTUnwrap(SketchTransform.frameMap(from: Self.flipped, to: .ground)).mirrored)
        XCTAssertNil(SketchTransform.frameMap(from: .offsetGround(y: 1), to: .ground), "parallel, not coplanar")
    }

    func testCurvedEntitiesKeepTheirWorldShapeThroughTheMap() throws {
        let arc = SketchEntity.arc(id: UUID(), center: SIMD2(1, 2), radius: 2, startAngle: 0.3, endAngle: 2.0)
        let ellipse = SketchEntity.ellipse(id: UUID(), center: SIMD2(-1, 1), radiusX: 3, radiusY: 1, rotation: 0.4)
        let polygon = SketchEntity.polygon(id: UUID(), center: SIMD2(2, -1), radius: 1.5, sides: 5, rotation: 0.2)
        for source in [Self.turned, Self.flipped] {
            let map = try XCTUnwrap(SketchTransform.frameMap(from: source, to: .ground))
            let out = try XCTUnwrap(SketchTransform.map(entities: [arc, ellipse, polygon], by: map))
            XCTAssertEqual(out.map(\.id), [arc.id, ellipse.id, polygon.id], "ids kept")
            // Arc: the same points in the world, start→end sweeping the same span.
            guard case let .arc(_, c, r, s, e) = out[0] else { return XCTFail("arc stays an arc") }
            let before = SketchEntity.arcPoints(center: SIMD2(1, 2), radius: 2, startAngle: 0.3, endAngle: 2.0,
                                                segmentsPerTurn: 64).map(source.toWorld)
            let after = SketchEntity.arcPoints(center: c, radius: r, startAngle: s, endAngle: e,
                                               segmentsPerTurn: 64).map(SketchPlane.ground.toWorld)
            XCTAssertEqual(before.count, after.count)
            // Reflected, the sweep runs the other way: compare reversed.
            for (a, b) in zip(before, map.mirrored ? after.reversed() : after) { assertWorld(a, b) }
            // Ellipse / polygon: every source sample has a match.
            func samples(_ e: SketchEntity) -> [SIMD2<Double>] {
                switch e {
                case let .ellipse(_, c, rx, ry, rot):
                    SketchEntity.ellipsePoints(center: c, radiusX: rx, radiusY: ry, rotation: rot, segments: 4)
                case let .polygon(_, c, r, n, rot):
                    (0..<n).map { c + SIMD2(cos(rot + Double($0) / Double(n) * 2 * .pi),
                                            sin(rot + Double($0) / Double(n) * 2 * .pi)) * r }
                default: []
                }
            }
            for (src, dst) in [(ellipse, out[1]), (polygon, out[2])] {
                let world = samples(dst).map(SketchPlane.ground.toWorld)
                for p in samples(src).map(source.toWorld) {
                    XCTAssertTrue(world.contains { simd_distance($0, p) < 1e-9 }, "\(p) kept")
                }
            }
        }
    }

    func testRectRefusesToTurnButFollowsAPureShift() throws {
        let rect = SketchEntity.rect(id: UUID(), min: .zero, max: SIMD2(2, 1))
        let turned = try XCTUnwrap(SketchTransform.frameMap(from: Self.turned, to: .ground))
        XCTAssertNil(SketchTransform.map(entities: [rect], by: turned))
        let shift = try XCTUnwrap(SketchTransform.frameMap(from: .ground,
            to: SketchPlane(origin: SIMD3(1, 0, 0), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 0, -1))))
        XCTAssertEqual(SketchTransform.map(entities: [rect], by: shift),
                       [.rect(id: rect.id, min: SIMD2(-1, 0), max: SIMD2(1, 1))])
    }

    func testMergeCarriesConstraintsDimensionsAndMetadata() throws {
        let line = SketchEntity.line(id: UUID(), a: .zero, b: SIMD2(4, 0))
        let arc = SketchEntity.arc(id: UUID(), center: SIMD2(0, 3), radius: 1, startAngle: 0, endAngle: 1)
        let construction = SketchEntity.line(id: UUID(), a: SIMD2(0, 1), b: SIMD2(1, 1))
        let horizontal = SketchConstraint(kind: .horizontal, refs: [ConstraintRef(entityID: line.id, role: .whole)])
        let arcEnd = SketchConstraint(kind: .fixed, refs: [ConstraintRef(entityID: arc.id, role: .endpointA)])
        let length = SketchDimension(kind: .distance, refs: [ConstraintRef(entityID: line.id, role: .endpointA),
                                                              ConstraintRef(entityID: line.id, role: .endpointB)],
                                     value: 4)
        let make = { (plane: SketchPlane) in
            Sketch(name: "S", plane: plane, entities: [line, arc, construction],
                   constructionEntityIDs: [construction.id], constraints: [horizontal, arcEnd],
                   dimensions: [length], circleRadiusDirections: [arc.id: SIMD2(1, 0)])
        }
        let target = Sketch(name: "T", plane: .ground)

        // A quarter turn: Horizontal reads Vertical in the target frame.
        let turned = try SketchMerge.merge([make(Self.turned)], into: target, features: FeatureGraph()).get()
        XCTAssertEqual(turned.merged.constraints.first { $0.id == horizontal.id }?.kind, .vertical)
        XCTAssertEqual(turned.merged.dimensions, [length])
        XCTAssertEqual(turned.merged.constructionEntityIDs, [construction.id])
        let dir = try XCTUnwrap(turned.merged.circleRadiusDirections[arc.id])
        assertWorld(SketchPlane.ground.toWorld(dir) - SketchPlane.ground.origin,
                    Self.turned.toWorld(SIMD2(1, 0)) - Self.turned.origin)

        // Flipped: the arc's ends swap, and so do refs to them.
        let flipped = try SketchMerge.merge([make(Self.flipped)], into: target, features: FeatureGraph()).get()
        XCTAssertEqual(flipped.merged.constraints.first { $0.id == arcEnd.id }?.refs.first?.role, .endpointB)
        guard case let .arc(_, c, r, _, e)? = flipped.merged.entities.first(where: { $0.id == arc.id })
        else { return XCTFail("arc kept") }
        assertWorld(SketchPlane.ground.toWorld(SketchEntity.arcPoint(center: c, radius: r, angle: e)),
                    Self.flipped.toWorld(SketchEntity.arcPoint(center: SIMD2(0, 3), radius: 1, angle: 0)))
    }

    func testAQuarterTurnSwapsALinesHorizontalAndVerticalDimensionKinds() throws {
        let a = SketchEntity.line(id: UUID(), a: .zero, b: SIMD2(4, 1))
        let b = SketchEntity.line(id: UUID(), a: SIMD2(0, 2), b: SIMD2(1, 5))
        var source = Sketch(name: "S", plane: Self.turned, entities: [a, b])
        source.lineDimensionKinds = [a.id: .horizontal, b.id: .vertical]
        let merged = try SketchMerge.merge([source], into: Sketch(name: "T", plane: .ground),
                                           features: FeatureGraph()).get().merged
        XCTAssertEqual(merged.lineDimensionKinds, [a.id: .vertical, b.id: .horizontal])
        // An odd turn cannot keep them at all.
        let s = 1 / sqrt(2.0)
        source.plane = SketchPlane(origin: .zero, xAxis: SIMD3(s, 0, -s), yAxis: SIMD3(-s, 0, -s))
        XCTAssertEqual(SketchMerge.merge([source], into: Sketch(plane: .ground), features: FeatureGraph()).failureValue,
                       .axisRelationCannotTurn)
    }

    func testMergeRefusesAxisRelationsUnderAnOddTurn() {
        let s = 1 / sqrt(2.0)
        let odd = SketchPlane(origin: .zero, xAxis: SIMD3(s, 0, -s), yAxis: SIMD3(-s, 0, -s))
        let line = SketchEntity.line(id: UUID(), a: .zero, b: SIMD2(1, 0))
        let source = Sketch(plane: odd, entities: [line],
                            constraints: [SketchConstraint(kind: .horizontal,
                                                           refs: [ConstraintRef(entityID: line.id, role: .whole)])])
        XCTAssertEqual(SketchMerge.merge([source], into: Sketch(plane: .ground), features: FeatureGraph()).failureValue,
                       .axisRelationCannotTurn)
    }
}

private extension Swift.Result {
    var failureValue: Failure? { if case .failure(let f) = self { return f }; return nil }
}

// MARK: - View model: the Sketch menu

@MainActor
final class SketchMenuTests: XCTestCase {
    private static var retained: [AnyObject] = []

    private final class SpyCamera: ViewportCameraControl {
        var worldUnitsPerPoint = 0.01
        var headOn: [SketchPlane] = []
        var cameraEyePosition: SIMD3<Double>? { nil }
        func fitScene() {}
        func moveCameraHeadOn(to plane: SketchPlane) { headOn.append(plane) }
        func animateToStandardView(_ view: StandardView) {}
        func setProjection(orthographic: Bool) {}
        func fitTo(bounds: (min: SIMD3<Float>, max: SIMD3<Float>)) {}
        func worldToScreenPoint(_ world: SIMD3<Double>) -> CGPoint? { nil }
        func offAxisDegrees(to plane: SketchPlane) -> Double { 0 }
        func orientationCubeLabels() -> [OrientationCube.FaceLabel] { [] }
        func gizmoWorldScale(at origin: SIMD3<Float>) -> Float { 1 }
    }

    private func makeViewModel() throws -> (EditorViewModel, SpyCamera) {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Sketch menu")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        let camera = SpyCamera()
        vm.cameraControl = camera
        Self.retained.append(vm)
        Self.retained.append(camera)
        return (vm, camera)
    }

    private func square(_ x0: Double, _ y0: Double, _ w: Double) -> [SketchEntity] {
        let c: [SIMD2<Double>] = [[x0, y0], [x0 + w, y0], [x0 + w, y0 + w], [x0, y0 + w]]
        return (0..<4).map { .line(id: UUID(), a: c[$0], b: c[($0 + 1) % 4]) }
    }

    @discardableResult
    private func seed(_ vm: EditorViewModel, _ entities: [SketchEntity], plane: SketchPlane = .ground,
                      name: String = "S") -> Sketch {
        let sketch = Sketch(name: name, plane: plane, entities: entities)
        vm.session.perform(AddSketchCommand(sketch: sketch))
        return sketch
    }

    private func sketch(_ vm: EditorViewModel, _ id: SketchID) -> Sketch? {
        vm.session.document.sketches.first { $0.id == id }
    }

    // MARK: Label

    func testButtonLabelCountsShapesAndNamesThePlane() {
        let lone = SketchEntity.circle(id: UUID(), center: SIMD2(10, 10), radius: 1)
        let guide = SketchEntity.line(id: UUID(), a: SIMD2(-5, -5), b: SIMD2(-4, -4))
        var s = Sketch(plane: .ground, entities: square(0, 0, 2) + [lone, guide])
        s.constructionEntityIDs = [guide.id]
        XCTAssertEqual(EditorViewModel.shapeCount(of: s), 2, "the square and the circle; construction ignored")
        XCTAssertEqual(EditorViewModel.planeName(of: .ground, constructionPlanes: []), L("Top plane"))
        XCTAssertEqual(EditorViewModel.planeName(of: .offsetGround(y: 3), constructionPlanes: []), L("Custom plane"))
        XCTAssertEqual(EditorViewModel.planeName(
            of: .offsetGround(y: 3),
            constructionPlanes: [ConstructionPlane(plane: .offsetGround(y: 3), size: 10)]), L("Construction plane"))
    }

    func testOtherSketchesOnThePlaneSkipHiddenAndParallelOnes() throws {
        let (vm, _) = try makeViewModel()
        let a = seed(vm, square(0, 0, 1), name: "A")
        seed(vm, square(5, 5, 1), plane: SketchFrameMapTests.turned, name: "B")
        seed(vm, square(0, 0, 1), plane: .offsetGround(y: 2), name: "Parallel")
        let hidden = seed(vm, square(0, 0, 1), name: "Hidden")
        vm.session.perform(SetItemVisibilityCommand(item: .sketch(hidden.id), isHidden: true))
        vm.openItemSketch(a.id)
        XCTAssertEqual(vm.otherSketchesOnActivePlane.map(\.name), ["B"])
    }

    // MARK: Rename

    func testRenameActiveSketchIgnoresBlankNames() throws {
        let (vm, _) = try makeViewModel()
        let a = seed(vm, square(0, 0, 1), name: "A")
        vm.openItemSketch(a.id)
        vm.renameActiveSketch(to: "  Bracket ")
        XCTAssertEqual(sketch(vm, a.id)?.name, "Bracket")
        vm.renameActiveSketch(to: "   ")
        XCTAssertEqual(sketch(vm, a.id)?.name, "Bracket", "blank keeps the old name")
    }

    // MARK: Move to Plane

    /// A vertical construction plane at x = 3, and a ray hitting it head-on.
    private let wall = SketchPlane(origin: SIMD3(3, 0, 0), xAxis: SIMD3(0, 0, -1), yAxis: SIMD3(0, 1, 0))
    private let atWall = Ray(origin: SIMD3<Float>(10, 1, 0), direction: SIMD3<Float>(-1, 0, 0))

    func testPickingAConstructionPlaneRehostsTheSketchAndUndoRestores() throws {
        let (vm, camera) = try makeViewModel()
        vm.session.perform(AddConstructionPlaneCommand(plane: ConstructionPlane(plane: wall, size: 20)))
        let a = seed(vm, square(0, 0, 1), name: "A")
        vm.openItemSketch(a.id)
        vm.beginMoveSketchToPlane()
        XCTAssertTrue(vm.isPickingSketchHostPlane)
        XCTAssertNotNil(vm.sketchAxisPickCancel)
        vm.handle(.tap(ray: atWall))
        XCTAssertFalse(vm.isPickingSketchHostPlane)
        XCTAssertEqual(sketch(vm, a.id)?.plane, wall)
        XCTAssertEqual(camera.headOn.last, wall)
        XCTAssertEqual(sketch(vm, a.id)?.entities.count, 4, "the drawing comes along")
        vm.session.undo()
        XCTAssertEqual(sketch(vm, a.id)?.plane, .ground)
    }

    func testCancelOrEmptySkyLeavesTheSketchWhereItWas() throws {
        let (vm, _) = try makeViewModel()
        vm.session.perform(AddConstructionPlaneCommand(plane: ConstructionPlane(plane: wall, size: 20)))
        let a = seed(vm, square(0, 0, 1), name: "A")
        vm.openItemSketch(a.id)
        vm.beginMoveSketchToPlane()
        vm.cancelSketchAxisPick()
        XCTAssertFalse(vm.isPickingSketchHostPlane)
        vm.handle(.tap(ray: atWall))
        XCTAssertEqual(sketch(vm, a.id)?.plane, .ground, "a tap after Cancel does not re-host")

        vm.beginMoveSketchToPlane()
        vm.handle(.tap(ray: Ray(origin: SIMD3<Float>(0, 5, 0), direction: SIMD3<Float>(0, 1, 0))))
        XCTAssertFalse(vm.isPickingSketchHostPlane, "empty sky ends the pick")
        XCTAssertEqual(sketch(vm, a.id)?.plane, .ground)
    }

    // MARK: New Sketch on Same Plane

    func testNewSketchHereStartsASeparateSketchOnTheSamePlane() throws {
        let (vm, camera) = try makeViewModel()
        let a = seed(vm, square(0, 0, 1), name: "A")
        vm.openItemSketch(a.id)
        let moves = camera.headOn.count
        vm.newSketchHere()
        guard case .sketching(let id, let tool) = vm.mode else { return XCTFail("still sketching") }
        XCTAssertNotEqual(id, a.id)
        XCTAssertEqual(tool, .line)
        XCTAssertEqual(sketch(vm, id)?.plane, .ground)
        XCTAssertEqual(camera.headOn.count, moves, "the camera stays")
        XCTAssertNotNil(sketch(vm, a.id), "the first sketch is kept")
    }

    // MARK: Merge

    func testMergeKeepsWorldGeometryAndFeaturesInOneUndoStep() async throws {
        let (vm, _) = try makeViewModel()
        let target = seed(vm, square(20, 20, 2), name: "Target")
        await vm.session.rebuildsSettled()
        let turnedLines = square(10, 10, 3)
        let turned = seed(vm, turnedLines, plane: SketchFrameMapTests.turned, name: "Turned")
        await vm.session.rebuildsSettled()
        let flippedLines = square(1, 1, 4)
        var flipped = Sketch(name: "Flipped", plane: SketchFrameMapTests.flipped, entities: flippedLines)
        let length = SketchDimension(kind: .distance,
                                     refs: [ConstraintRef(entityID: flippedLines[0].id, role: .endpointA),
                                            ConstraintRef(entityID: flippedLines[0].id, role: .endpointB)],
                                     value: 4)
        flipped.dimensions = [length]
        vm.session.perform(AddSketchCommand(sketch: flipped))
        await vm.session.rebuildsSettled()

        // An extrude off the flipped sketch: it grows along its own normal (down).
        let bodyID = BodyID()
        let extrude = FeatureNode(name: "Extrude", kind: .extrude(
            profile: ProfileRef(sketchID: flipped.id, entityIDs: flippedLines.map(\.id), holeEntityIDs: [],
                                seedPoint: SIMD2(3, 3)),
            plane: PlaneRef(source: .sketch(flipped.id)), distance: Expr(value: 5),
            symmetric: false, boolean: BooleanIntent(op: .newBody, resolvedTargets: []), extraProfiles: []),
            outputBodyIDs: [bodyID])
        vm.session.recordAndRebuild([extrude], title: "Extrude")
        await vm.session.rebuildsSettled()
        XCTAssertNil(vm.session.lastEvalErrors[extrude.id])
        let body = try XCTUnwrap(vm.session.document.body(with: bodyID))
        let volume = MeasureKit.volume(of: body)
        let bounds = try XCTUnwrap(SlicerExport.worldBounds([body]))
        XCTAssertEqual(volume, 80, accuracy: 1e-6)

        func worldEnds(_ s: Sketch, _ ids: [UUID]) -> [SIMD3<Double>] {
            s.entities.filter { ids.contains($0.id) }.flatMap { e -> [SIMD3<Double>] in
                guard case let .line(_, a, b) = e else { return [] }
                return [s.plane.toWorld(a), s.plane.toWorld(b)]
            }
        }
        let before = worldEnds(turned, turnedLines.map(\.id)) + worldEnds(flipped, flippedLines.map(\.id))
        let undoDepth = vm.session.undoStack.undoCommands.count

        vm.openItemSketch(target.id)
        await vm.session.rebuildsSettled()
        XCTAssertEqual(Set(vm.otherSketchesOnActivePlane.map(\.id)), [turned.id, flipped.id])
        vm.mergeSketchesOnActivePlane()
        await vm.session.rebuildsSettled()

        let merged = try XCTUnwrap(sketch(vm, target.id))
        XCTAssertNil(sketch(vm, turned.id))
        XCTAssertNil(sketch(vm, flipped.id))
        XCTAssertEqual(merged.entities.count, 12)
        XCTAssertEqual(merged.dimensions, [length])
        let after = worldEnds(merged, (turnedLines + flippedLines).map(\.id))
        XCTAssertEqual(before.count, after.count)
        for (a, b) in zip(before, after) { XCTAssertLessThan(simd_distance(a, b), 1e-9) }

        // The feature now names the target, and builds the same solid.
        guard case let .extrude(profile, plane, distance, _, _, _)? = vm.session.document.features.node(extrude.id)?.kind
        else { return XCTFail("extrude kept") }
        XCTAssertEqual(profile.sketchID, target.id)
        XCTAssertEqual(plane.source, .sketch(target.id))
        XCTAssertEqual(distance.value, -5, "the target faces the other way")
        XCTAssertNil(vm.session.lastEvalErrors[extrude.id])
        let rebuilt = try XCTUnwrap(vm.session.document.body(with: bodyID))
        XCTAssertEqual(MeasureKit.volume(of: rebuilt), volume, accuracy: 1e-6)
        let rebuiltBounds = try XCTUnwrap(SlicerExport.worldBounds([rebuilt]))
        XCTAssertLessThan(simd_distance(rebuiltBounds.min, bounds.min), 1e-6)
        XCTAssertLessThan(simd_distance(rebuiltBounds.max, bounds.max), 1e-6)

        XCTAssertEqual(vm.session.undoStack.undoCommands.count, undoDepth + 1, "one undo step")
        vm.session.undo()
        await vm.session.rebuildsSettled()
        XCTAssertEqual(sketch(vm, turned.id)?.entities, turnedLines)
        XCTAssertEqual(sketch(vm, flipped.id)?.entities, flippedLines)
        XCTAssertEqual(sketch(vm, target.id)?.entities.count, 4)
        guard case let .extrude(p0, _, _, _, _, _)? = vm.session.document.features.node(extrude.id)?.kind
        else { return XCTFail("extrude kept") }
        XCTAssertEqual(p0.sketchID, flipped.id)
    }
}
