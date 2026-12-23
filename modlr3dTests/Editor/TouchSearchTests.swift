//
//  TouchSearchTests.swift
//  modlr3dTests
//
//  Done in Extrude, Sweep and Loft looks for the bodies the tool touches off
//  the main actor (`TouchSearch`), under the "Computing…" panel: which
//  bodies Auto, Union, Subtract and Intersect pick, Cancel, and a Done
//  dropped when the tool closes, switches or the document changes.
//
//  Every tool here is the same solid: a 4 x 4 square over world x 0…4,
//  z -4…0, from y 0 to y 10 (volume 160), extruded, swept up a line, or
//  lofted to the same square 10 above. Box A (x 2…6, y 3…7) shares
//  2 x 4 x 4 = 32 with it, box B (x -2…2) the same on the other side.
//

import XCTest
import SwiftData
import simd
import Euclid
@testable import modlr3d

@MainActor
final class TouchSearchTests: XCTestCase {

    private static var retained: [EditorViewModel] = []

    override func tearDown() {
        #if DEBUG
        waitUntil("searches end") {
            EditorViewModel.TouchSearchDebug.counts.all == EditorViewModel.TouchSearchDebug.searchesEnded
        }
        EditorViewModel.TouchSearchDebug.reset()
        EditorViewModel.RevolvePreviewDebug.reset()
        #endif
        super.tearDown()
    }

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Touch Search")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20,
                           _ done: @escaping () -> Bool) {
        let landed = expectation(description: what)
        func poll() {
            if done() { landed.fulfill() } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }
        poll()
        wait(for: [landed], timeout: timeout)
    }

    /// A box centred at (x, z) with its base at y = `base`, as a history feature.
    @discardableResult
    private func addBox(_ vm: EditorViewModel, x: Double, z: Double, side: Double = 4, height: Double = 4,
                        base: Double = 3) -> BodyID {
        let body = BodyID()
        var placement = Transform3D.identity
        placement.translation = SIMD3(x, base, z)
        vm.session.recordAndRebuild([FeatureNode(
            id: FeatureID(), name: "Box",
            kind: .primitive(spec: .box(width: side, depth: side, height: height), placement: placement),
            outputBodyIDs: [body])], title: "Box") {}
        waitUntil("box") { !vm.session.isRebuildPending && vm.session.document.body(with: body) != nil }
        return body
    }

    private func bodyVolume(_ vm: EditorViewModel, _ id: BodyID) throws -> Double {
        OCCTKernel.volume(try XCTUnwrap(vm.session.document.body(with: id)?.brep))
    }

    private func waitDone(_ vm: EditorViewModel) {
        waitUntil("done") { vm.toolContext == nil && !vm.session.isRebuildPending }
    }

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 20, Float(z)), direction: SIMD3(0, -1, 0))
    }

    private func up(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), -20, Float(z)), direction: SIMD3(0, 1, 0))
    }

    private func addSketch(_ vm: EditorViewModel, _ plane: SketchPlane, _ entities: [SketchEntity]) {
        vm.session.perform(AddSketchCommand(sketch: Sketch(name: "S", plane: plane, entities: entities)))
    }

    /// The ground square u 0…4, v 0…4 (world x 0…4, z -4…0) armed in Extrude.
    private func armProfile(_ vm: EditorViewModel, min: SIMD2<Double> = SIMD2(0, 0),
                            max: SIMD2<Double> = SIMD2(4, 4), plane: SketchPlane = .ground) throws {
        addSketch(vm, plane, [.rect(id: UUID(), min: min, max: max)])
        let c = plane.toWorld((min + max) / 2)
        let hit = try XCTUnwrap(vm.profileHit(ray: up(c.x, c.z)))
        vm.startExtrude(with: hit)
        XCTAssertEqual(vm.mode, .extruding)
    }

    private enum Tool: CaseIterable { case extrude, sweep, loft }

    /// The 160 tool armed and ready for Done.
    private func arm(_ tool: Tool, _ vm: EditorViewModel) throws {
        switch tool {
        case .extrude:
            try armProfile(vm)
            vm.setExtrudeDistance(10)
        case .sweep:
            // A vertical sketch through z = -2 with the path x = 2, y 0…10.
            addSketch(vm, SketchPlane(origin: SIMD3(0, 0, -2), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0)),
                      [.line(id: UUID(), a: SIMD2(2, 0), b: SIMD2(2, 10))])
            try armProfile(vm)
            vm.beginSweepPathPick()
            XCTAssertEqual(vm.mode, .pickingSweepPath)
            vm.handle(.tap(ray: Ray(origin: SIMD3(2, 5, 20), direction: SIMD3(0, 0, -1))))
            guard case .sweep = vm.toolContext?.kind else { return XCTFail("no path") }
            // The exact sweep is built off the main actor.
            waitUntil("the sweep is built") { vm.toolContext?.preview != nil }
        case .loft:
            addSketch(vm, .offsetGround(y: 10), [.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(4, 4))])
            try armProfile(vm)
            vm.beginLoftProfilePick()
            XCTAssertEqual(vm.mode, .pickingLoftProfiles)
            vm.handle(.tap(ray: down(2, -2)))
            XCTAssertEqual(vm.toolContext?.loftProfiles.count, 2)
        }
        XCTAssertNotNil(vm.toolContext?.preview)
    }

    /// Leave the tool for another without closing it.
    private func switchTool(_ tool: Tool, _ vm: EditorViewModel) {
        switch tool {
        case .extrude: vm.beginSweepPathPick()
        case .sweep, .loft: vm.returnToProfileExtrude()
        }
    }

    #if DEBUG
    // MARK: Which bodies

    func testAutoOverABodyJoinsItOffTheMainActor() throws {
        for tool in Tool.allCases {
            EditorViewModel.TouchSearchDebug.reset()
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            vm.commitTool()
            XCTAssertTrue(vm.isComputingFaceCommit, "\(tool)")
            XCTAssertNotNil(vm.toolContext, "\(tool)")
            vm.setBooleanOverride(.newBody)
            XCTAssertEqual(vm.toolContext?.booleanOverride, .auto, "\(tool): fixed meanwhile")
            if tool == .extrude {
                vm.setExtrudeDistance(5)
                XCTAssertEqual(vm.toolContext?.distance, 10, "fixed meanwhile")
            }
            waitDone(vm)
            XCTAssertEqual(vm.session.document.bodies.count, 1, "\(tool)")
            // 160 + 64 - 32.
            XCTAssertEqual(try bodyVolume(vm, a), 192, accuracy: 1e-3, "\(tool)")
            XCTAssertFalse(vm.isComputingFaceCommit)
            XCTAssertEqual(EditorViewModel.TouchSearchDebug.counts.main, 0, "\(tool)")
            XCTAssertEqual(EditorViewModel.TouchSearchDebug.counts.all, 1, "\(tool)")
            XCTAssertEqual(EditorViewModel.TouchSearchDebug.meshFallbacks, 0, "\(tool)")
        }
    }

    /// 0.1 beside the tool: near enough to be searched, not touching.
    func testAutoBesideABodyMakesANewBody() throws {
        for tool in Tool.allCases {
            let vm = try makeViewModel()
            let beside = addBox(vm, x: 6.1, z: -2)
            try arm(tool, vm)
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(vm.session.document.bodies.count, 2, "\(tool)")
            XCTAssertEqual(try bodyVolume(vm, beside), 64, accuracy: 1e-6, "\(tool)")
        }
    }

    /// Box x 4…8 shares only the tool's side wall.
    func testFlushSideContactJoinsOnlyOnAnExplicitUnion() throws {
        for tool in Tool.allCases {
            for override in [BooleanOverride.auto, .union] {
                let vm = try makeViewModel()
                let flush = addBox(vm, x: 6, z: -2)
                try arm(tool, vm)
                vm.setBooleanOverride(override)
                vm.commitTool()
                waitDone(vm)
                XCTAssertEqual(vm.session.document.bodies.count, override == .union ? 1 : 2,
                               "\(tool) \(override)")
                XCTAssertEqual(try bodyVolume(vm, flush), override == .union ? 224 : 64,
                               accuracy: 1e-3, "\(tool) \(override)")
            }
        }
    }

    /// Sharing only an edge (the box's x = 4, z = 0) or a corner is not
    /// contact a Union joins across.
    func testAnEdgeOrACornerDoesNotJoinOnAnExplicitUnion() throws {
        for tool in Tool.allCases {
            for base in [3.0, 10] {
                let vm = try makeViewModel()
                let beside = addBox(vm, x: 6, z: 2, base: base)
                try arm(tool, vm)
                vm.setBooleanOverride(.union)
                vm.commitTool()
                waitDone(vm)
                XCTAssertEqual(vm.session.document.bodies.count, 2, "\(tool) \(base)")
                XCTAssertEqual(try bodyVolume(vm, beside), 64, accuracy: 1e-6, "\(tool) \(base)")
            }
        }
    }

    /// The tool's end edge x = 4, at y = 10 or at the sketch plane: Extrude's
    /// overlap past its ends must not turn it into a face.
    func testAnEdgeAtTheToolsEndDoesNotJoinOnAnExplicitUnion() throws {
        for tool in Tool.allCases {
            for base in [10.0, -4] {
                let vm = try makeViewModel()
                let beside = addBox(vm, x: 6, z: -2, base: base)
                try arm(tool, vm)
                vm.setBooleanOverride(.union)
                vm.commitTool()
                waitDone(vm)
                XCTAssertEqual(vm.session.document.bodies.count, 2, "\(tool) \(base)")
                XCTAssertEqual(try bodyVolume(vm, beside), 64, accuracy: 1e-6, "\(tool) \(base)")
            }
        }
    }

    /// A shared face at the tool's end joins, however small.
    func testAFaceAtTheToolsEndJoinsOnAnExplicitUnion() throws {
        for (x, shared) in [(2.0, "all"), (5.99, "a 0.01 strip")] {
            for base in [10.0, -4] {
                let vm = try makeViewModel()
                let box = addBox(vm, x: x, z: -2, base: base)
                try arm(.extrude, vm)
                vm.setBooleanOverride(.union)
                vm.commitTool()
                waitDone(vm)
                XCTAssertEqual(vm.session.document.bodies.count, 1, "\(shared) \(base)")
                XCTAssertEqual(try bodyVolume(vm, box), 224, accuracy: 0.05, "\(shared) \(base)")
            }
        }
    }

    /// A body met only along an edge comes first in the document: Union still
    /// joins the one the tool runs into.
    func testUnionPassesOverAnEdgeForTheBodyItOverlaps() throws {
        for tool in Tool.allCases {
            let vm = try makeViewModel()
            let edge = addBox(vm, x: 6, z: 2), a = addBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            vm.setBooleanOverride(.union)
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(try bodyVolume(vm, edge), 64, accuracy: 1e-6, "\(tool)")
            XCTAssertEqual(try bodyVolume(vm, a), 192, accuracy: 1e-3, "\(tool)")
        }
    }

    func testSubtractCutsEveryBodyItMeetsInOneUndoStep() throws {
        for tool in Tool.allCases {
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2), b = addBox(vm, x: 0, z: -2)
            try arm(tool, vm)
            vm.setBooleanOverride(.subtract)
            vm.commitTool()
            waitDone(vm)
            for id in [a, b] { XCTAssertEqual(try bodyVolume(vm, id), 32, accuracy: 1e-3, "\(tool)") }
            vm.session.undo()
            waitUntil("undone") { !vm.session.isRebuildPending }
            for id in [a, b] { XCTAssertEqual(try bodyVolume(vm, id), 64, accuracy: 1e-6, "\(tool)") }
        }
    }

    func testIntersectKeepsOnlyTheFirst() throws {
        for tool in Tool.allCases {
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2), b = addBox(vm, x: 0, z: -2)
            try arm(tool, vm)
            vm.setBooleanOverride(.intersect)
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(vm.session.document.bodies.count, 2, "\(tool)")
            XCTAssertEqual(try bodyVolume(vm, a), 32, accuracy: 1e-3, "\(tool)")
            XCTAssertEqual(try bodyVolume(vm, b), 64, accuracy: 1e-6, "\(tool)")
        }
    }

    func testSubtractMeetingNothingSaysSoAndKeepsTheTool() throws {
        for tool in Tool.allCases {
            let vm = try makeViewModel()
            let beside = addBox(vm, x: 6.1, z: -2)
            try arm(tool, vm)
            vm.setBooleanOverride(.subtract)
            vm.commitTool()
            waitUntil("refused") { vm.errorMessage != nil }
            XCTAssertNotNil(vm.toolContext, "\(tool)")
            XCTAssertFalse(vm.isComputingFaceCommit)
            XCTAssertEqual(try bodyVolume(vm, beside), 64, accuracy: 1e-6, "\(tool)")
            XCTAssertEqual(vm.session.document.features.nodes.count, 1, "\(tool): only the box")
        }
    }

    // MARK: Leaving the Done

    func testCancelKeepsTheToolAndDoneThenWorks() throws {
        for tool in Tool.allCases {
            EditorViewModel.TouchSearchDebug.reset()
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            EditorViewModel.TouchSearchDebug.delay = 0.5
            vm.commitTool()
            XCTAssertTrue(vm.isComputingFaceCommit)
            vm.cancelFaceCommit()
            XCTAssertFalse(vm.isComputingFaceCommit)
            waitUntil("the search ends") { EditorViewModel.TouchSearchDebug.searchesEnded == 1 }
            XCTAssertNotNil(vm.toolContext, "\(tool): the tool stays")
            XCTAssertNil(vm.errorMessage)
            XCTAssertFalse(vm.session.isRebuildPending)
            XCTAssertEqual(vm.session.document.features.nodes.count, 1, "\(tool): nothing committed")
            EditorViewModel.TouchSearchDebug.delay = 0
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(try bodyVolume(vm, a), 192, accuracy: 1e-3, "\(tool)")
        }
    }

    func testClosingTheToolDropsItsDone() throws {
        for tool in Tool.allCases {
            EditorViewModel.TouchSearchDebug.reset()
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            EditorViewModel.TouchSearchDebug.delay = 0.5
            vm.commitTool()
            vm.cancelTool()
            XCTAssertFalse(vm.isComputingFaceCommit, "\(tool): the panel goes at once")
            waitUntil("the search ends") { EditorViewModel.TouchSearchDebug.searchesEnded == 1 }
            XCTAssertFalse(vm.session.isRebuildPending)
            XCTAssertEqual(vm.session.document.features.nodes.count, 1, "\(tool)")
            XCTAssertEqual(try bodyVolume(vm, a), 64, accuracy: 1e-6, "\(tool)")
        }
    }

    func testSwitchingTheToolDropsItsDone() throws {
        for tool in Tool.allCases {
            EditorViewModel.TouchSearchDebug.reset()
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            EditorViewModel.TouchSearchDebug.delay = 0.5
            vm.commitTool()
            switchTool(tool, vm)
            XCTAssertFalse(vm.isComputingFaceCommit, "\(tool): the panel goes at once")
            waitUntil("the search ends") { EditorViewModel.TouchSearchDebug.searchesEnded == 1 }
            XCTAssertFalse(vm.session.isRebuildPending)
            XCTAssertNotNil(vm.toolContext, "\(tool)")
            XCTAssertEqual(vm.session.document.features.nodes.count, 1, "\(tool)")
            XCTAssertEqual(try bodyVolume(vm, a), 64, accuracy: 1e-6, "\(tool)")
        }
    }

    func testAChangedDocumentDropsTheDone() throws {
        for tool in Tool.allCases {
            EditorViewModel.TouchSearchDebug.reset()
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            EditorViewModel.TouchSearchDebug.delay = 1
            vm.commitTool()
            addBox(vm, x: 40, z: 40)
            waitUntil("the search ends") { EditorViewModel.TouchSearchDebug.searchesEnded == 1 }
            XCTAssertFalse(vm.session.isRebuildPending)
            XCTAssertNotNil(vm.toolContext, "\(tool)")
            XCTAssertEqual(vm.session.document.features.nodes.count, 2, "\(tool): only the boxes")
            XCTAssertEqual(vm.session.document.bodies.count, 2, "\(tool)")
            XCTAssertEqual(try bodyVolume(vm, a), 64, accuracy: 1e-6, "\(tool)")
        }
    }

    func testTapsDoNotEditTheToolWhileItsDoneRuns() throws {
        let vm = try makeViewModel()
        addBox(vm, x: 4, z: -2)
        try arm(.loft, vm)
        addSketch(vm, .offsetGround(y: 20), [.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(4, 4))])
        EditorViewModel.TouchSearchDebug.delay = 0.5
        vm.commitTool()
        vm.pickLoftProfile(ray: Ray(origin: SIMD3(2, 30, -2), direction: SIMD3(0, -1, 0)))
        XCTAssertEqual(vm.toolContext?.loftProfiles.count, 2, "fixed meanwhile")
        XCTAssertTrue(vm.isComputingFaceCommit)
        waitDone(vm)
    }

    // MARK: Extrude only

    /// A sketch on box (0…4)² x y 0…4's top face meets it only through the
    /// tool's pad.
    func testASketchOnATopFacePulledUpJoinsAndPushedDownCuts() throws {
        for (distance, expected) in [(5.0, 64.0 + 80), (-2, 64 - 32)] {
            let vm = try makeViewModel()
            let box = addBox(vm, x: 2, z: -2, base: 0)
            try armProfile(vm, plane: .offsetGround(y: 4))
            vm.setExtrudeDistance(distance)
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(vm.session.document.bodies.count, 1, "\(distance)")
            XCTAssertEqual(try bodyVolume(vm, box), expected, accuracy: 1e-3, "\(distance)")
        }
    }

    /// A 2 x 2 hole pushed from y 4 down to y -8: through the first box
    /// (y 0…4) and 2 into the second (y -10…-6), which it never pushes into
    /// at the sample.
    func testPushedThroughOneBoxIntoAnotherCutsBoth() throws {
        let vm = try makeViewModel()
        let upper = addBox(vm, x: 2, z: -2, base: 0), lower = addBox(vm, x: 2, z: -2, base: -10)
        try armProfile(vm, min: SIMD2(1, 1), max: SIMD2(3, 3), plane: .offsetGround(y: 4))
        vm.setExtrudeDistance(-12)
        vm.commitTool()
        waitDone(vm)
        XCTAssertEqual(try bodyVolume(vm, upper), 64 - 16, accuracy: 1e-3)
        XCTAssertEqual(try bodyVolume(vm, lower), 64 - 8, accuracy: 1e-3)
    }

    /// y -3…3 meets box A (y 1…5) over 2 x 4 x 2.
    func testSymmetricOverABodyJoinsIt() throws {
        let vm = try makeViewModel()
        let a = addBox(vm, x: 4, z: -2, base: 1)
        try armProfile(vm)
        vm.setExtrudeDistance(3)
        vm.setExtrudeSymmetric(true)
        vm.commitTool()
        waitDone(vm)
        XCTAssertEqual(vm.session.document.bodies.count, 1)
        XCTAssertEqual(try bodyVolume(vm, a), 96 + 64 - 16, accuracy: 1e-3)
    }

    // MARK: Helix

    func testAHelixSweepCommitsOverABodyAndAppliesAgainAfterCancel() throws {
        let vm = try makeViewModel()
        // The profile u 0…2, v 0…2 (world x 0…2, z -2…0) sits inside this box.
        let box = addBox(vm, x: 1, z: -1, side: 4, height: 2, base: -1)
        try armProfile(vm, max: SIMD2(2, 2))
        EditorViewModel.TouchSearchDebug.delay = 0.5
        vm.commitHelixSweep(radius: 5, pitch: 4, turns: 1)
        XCTAssertTrue(vm.isComputingFaceCommit)
        vm.cancelFaceCommit()
        waitUntil("the search ends") { EditorViewModel.TouchSearchDebug.searchesEnded == 1 }
        XCTAssertNotNil(vm.toolContext)
        XCTAssertEqual(vm.mode, .extruding)
        XCTAssertTrue(ToolPillState.canApply(vm), "a helix has no picked path but can still apply")
        EditorViewModel.TouchSearchDebug.delay = 0
        vm.commitTool()
        waitDone(vm)
        XCTAssertEqual(vm.session.document.bodies.count, 1, "joined")
        XCTAssertGreaterThan(try bodyVolume(vm, box), 32 + 1)
    }
    #endif

    // MARK: The search as a value

    private func meshBody(_ mesh: Euclid.Mesh) -> Body {
        Body(id: BodyID(), name: "Mesh", euclidMesh: mesh, revision: 1)
    }

    private let toolMesh = Euclid.Mesh.cube(center: Vector(0, 0, 0), size: 2)

    func testAMeshOnlyBodyIsFoundThroughTheMesh() {
        #if DEBUG
        defer { EditorViewModel.TouchSearchDebug.reset() }
        #endif
        let body = meshBody(.cube(center: Vector(1, 0, 0), size: 2))
        let found = TouchSearch(candidates: [body], sourceID: nil, override: .auto, sample: nil)
            .run(tool: nil, toolMesh: toolMesh, token: CancelToken())
        XCTAssertEqual(found.map(\.target.id), [body.id])
        XCTAssertEqual(found.first?.pushesIn, false)
        #if DEBUG
        XCTAssertEqual(EditorViewModel.TouchSearchDebug.meshFallbacks, 1)
        #endif
    }

    /// A mesh-only body beside the end of a padded tool: the unpadded mesh
    /// tells an edge from a face.
    func testAMeshOnlyBodyAtTheToolsEndJoinsAcrossAFaceOnly() {
        #if DEBUG
        defer { EditorViewModel.TouchSearchDebug.reset() }
        #endif
        let padded = Euclid.Mesh.cube(center: Vector(0, 0, 0), size: Vector(2, 2.002, 2))
        // On the end's edge x = 1, y = 1; and flush against the wall x = 1.
        for (y, joins) in [(2.0, false), (0, true)] {
            let body = meshBody(.cube(center: Vector(2, y, 0), size: 2))
            let plain = toolMesh
            let found = TouchSearch(candidates: [body], sourceID: nil, override: .union, sample: nil,
                                    contactTool: { (nil, plain) })
                .run(tool: nil, toolMesh: padded, token: CancelToken())
            XCTAssertEqual(!found.isEmpty, joins, "\(y)")
        }
    }

    func testAutoWithoutASampleStopsAtTheFirst() {
        #if DEBUG
        defer { EditorViewModel.TouchSearchDebug.reset() }
        #endif
        let first = meshBody(.cube(center: Vector(1, 0, 0), size: 2))
        let second = meshBody(.cube(center: Vector(-1, 0, 0), size: 2))
        let found = TouchSearch(candidates: [first, second], sourceID: nil, override: .auto, sample: nil)
            .run(tool: nil, toolMesh: toolMesh, token: CancelToken())
        XCTAssertEqual(found.map(\.target.id), [first.id])
    }

    func testAPushedInBodyMakesAutoTakeEveryTouchedBody() {
        #if DEBUG
        defer { EditorViewModel.TouchSearchDebug.reset() }
        #endif
        let first = meshBody(.cube(center: Vector(1, 0, 0), size: 2))
        let second = meshBody(.cube(center: Vector(-1, 0, 0), size: 2))
        let found = TouchSearch(candidates: [first, second], sourceID: nil, override: .auto,
                                sample: Vector(-0.5, 0, 0))
            .run(tool: nil, toolMesh: toolMesh, token: CancelToken())
        XCTAssertEqual(found.map(\.target.id), [first.id, second.id])
        XCTAssertEqual(found.map(\.pushesIn), [false, true])
    }

    func testACancelledTokenReturnsEarly() {
        #if DEBUG
        defer { EditorViewModel.TouchSearchDebug.reset() }
        #endif
        let token = CancelToken()
        token.isCancelled = true
        let found = TouchSearch(candidates: [meshBody(.cube(center: Vector(1, 0, 0), size: 2))],
                                sourceID: nil, override: .subtract, sample: nil)
            .run(tool: nil, toolMesh: toolMesh, token: token)
        XCTAssertTrue(found.isEmpty)
        #if DEBUG
        XCTAssertEqual(EditorViewModel.TouchSearchDebug.meshFallbacks, 0)
        #endif
    }

    // MARK: Contact, decided on the exact solids

    private func profile(_ entity: SketchEntity) throws -> Profile {
        try XCTUnwrap(ProfileDetector.detectProfiles(
            in: Sketch(name: "S", plane: .ground, entities: [entity])).first)
    }

    /// A solid over y from…to whose mesh is the one it is displayed with, in
    /// single precision, as a reopened body or a boolean's result has it.
    private func solid(_ outer: SketchEntity, hole: SketchEntity? = nil,
                       from: Double, to: Double) throws -> Body {
        let plane = SketchPlane.ground
        let brep = try XCTUnwrap(OCCTKernel.extrudeSolid(
            outer: profile(outer), holes: hole.map { [try profile($0)] } ?? [], extras: [],
            zMin: from, zMax: to, origin: plane.origin, xAxis: plane.xAxis, yAxis: plane.yAxis,
            normal: plane.normal))
        var body = Body(id: BodyID(), name: "Solid", euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body.adoptBRep(brep))
        return body
    }

    private func rect(_ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double) -> SketchEntity {
        .rect(id: UUID(), min: SIMD2(x0, y0), max: SIMD2(x1, y1))
    }

    private func unionTouches(_ target: Body, _ tool: Body, mesh: Euclid.Mesh? = nil) -> Bool {
        TouchSearch.touches(target, worldTarget: { target.euclidMesh() }, tool: tool.brep,
                            toolMesh: mesh ?? tool.euclidMesh(),
                            contactTool: { (tool.brep, mesh ?? tool.euclidMesh()) })
    }

    /// 4.1, 4.2 and 4.3 round to either side in the displayed mesh; the
    /// contact is the exact solids' all the same.
    func testAUnionJoinsAcrossASharedFaceWhereTheMeshIsRounded() throws {
        for h in [4.1, 4.2, 4.3] {
            let base = try solid(rect(0, 0, 4, 4), from: 0, to: h)
            let tool = try solid(rect(1, 1, 3, 3), from: h, to: h + 5)
            let mesh = Euclid.Mesh.cube(center: Vector(2, h + 2.5, -2), size: Vector(2, 5, 2))
            XCTAssertTrue(unionTouches(base, tool, mesh: mesh), "\(h)")
        }
    }

    func testAUnionDoesNotJoinAcrossAnEdgeWhereTheMeshIsRounded() throws {
        for x in [4.1, 4.2, 4.3] {
            for h in [4.1, 4.2, 4.3] {
                let base = try solid(rect(0, 0, x, 4), from: 0, to: h)
                let tool = try solid(rect(x, 0, x + 2, 4), from: h, to: h + 5)
                let mesh = Euclid.Mesh.cube(center: Vector(x + 1, h + 2.5, -2), size: Vector(2, 5, 4))
                XCTAssertFalse(unionTouches(base, tool, mesh: mesh), "\(x) \(h)")
            }
        }
    }

    /// A post filling a ring's hole meets it only on the round wall.
    func testAUnionJoinsAcrossARoundWall() throws {
        let hole = SketchEntity.circle(id: UUID(), center: SIMD2(0, 0), radius: 4.1)
        let ring = try solid(.circle(id: UUID(), center: SIMD2(0, 0), radius: 7), hole: hole, from: 0, to: 6)
        let post = try solid(hole, from: 1, to: 5)
        XCTAssertTrue(unionTouches(ring, post))
        XCTAssertTrue(unionTouches(post, ring))
    }

    /// Cancel while the kernel works fails its every op; the meshes, slow
    /// against a coil, must not take over.
    func testACancelledKernelDoesNotFallBackToTheMeshes() throws {
        #if DEBUG
        defer { EditorViewModel.TouchSearchDebug.reset() }
        #endif
        let base = try solid(rect(0, 0, 4, 4), from: 0, to: 4)
        let tool = try solid(rect(1, 1, 3, 3), from: 2, to: 9)
        let token = CancelToken()
        token.isCancelled = true
        let touches = OCCTKernel.withCancelToken(token.occtToken) {
            TouchSearch.touches(
                base, worldTarget: { XCTFail("no mesh is needed"); return base.euclidMesh() },
                tool: tool.brep, toolMesh: tool.euclidMesh(), contactTool: nil,
                isCancelled: { token.isCancelled })
        }
        XCTAssertFalse(touches)
        #if DEBUG
        XCTAssertEqual(EditorViewModel.TouchSearchDebug.meshFallbacks, 0)
        #endif
    }

    /// Two posts side by side meet along one line.
    func testAUnionDoesNotJoinRoundWallsThatOnlyTouch() throws {
        let a = try solid(.circle(id: UUID(), center: SIMD2(0, 0), radius: 3), from: 0, to: 6)
        let b = try solid(.circle(id: UUID(), center: SIMD2(6, 0), radius: 3), from: 0, to: 6)
        XCTAssertFalse(unionTouches(a, b))
    }

    /// The exact solid's range matches the padded mesh along the normal (+y
    /// on the ground).
    func testOverlapExtrudeRangeMatchesTheMesh() throws {
        let square = try XCTUnwrap(ProfileDetector.detectProfiles(in: Sketch(
            name: "S", plane: .ground, entities: [.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(4, 4))])).first)
        for (distance, symmetric) in [(5.0, false), (-5, false), (3, true), (-3, true)] {
            let mesh = KernelOps.overlapExtrudeTool(
                profile: square, holes: [], extraProfiles: [],
                in: .ground, distance: distance, symmetric: symmetric)
            let z = KernelOps.overlapExtrudeRange(distance: distance, symmetric: symmetric)
            XCTAssertEqual(mesh.bounds.min.y, z.zMin, accuracy: 1e-9, "\(distance) \(symmetric)")
            XCTAssertEqual(mesh.bounds.max.y, z.zMax, accuracy: 1e-9, "\(distance) \(symmetric)")

            let plain = KernelOps.overlapExtrudeTool(
                profile: square, holes: [], extraProfiles: [],
                in: .ground, distance: distance, symmetric: symmetric, pad: 0)
            let own = KernelOps.overlapExtrudeRange(distance: distance, symmetric: symmetric, pad: 0)
            XCTAssertEqual(own.zMin, z.zMin + 0.001, accuracy: 1e-9)
            XCTAssertEqual(own.zMax, z.zMax - 0.001, accuracy: 1e-9)
            XCTAssertEqual(plain.bounds.min.y, own.zMin, accuracy: 1e-9)
            XCTAssertEqual(plain.bounds.max.y, own.zMax, accuracy: 1e-9)
        }
    }
}
