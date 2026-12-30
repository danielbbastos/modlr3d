//
//  ToolCommitOffMainTests.swift
//  modlr3dTests
//
//  After Done's search, a profile tool's result lands through the rebuild
//  queue: the replay, or the mesh boolean (`ToolMeshCommit`) off the main
//  actor. The "Computing…" card stays up until it lands, and its Cancel, the
//  tool's own Cancel and Undo all work through either stage.
//
//  Every face tool here is the same solid as in TouchSearchTests: a 4 x 4
//  square over world x 0…4, z -4…0, from y 0 to y 10 (volume 160). A box
//  at x 2…6, y 3…7 shares 32 with it, one at x -2…2 the same on the other
//  side.
//

import XCTest
import SwiftData
import simd
import Euclid
@testable import modlr3d

#if DEBUG
@MainActor
final class ToolCommitOffMainTests: XCTestCase {

    private static var retained: [EditorViewModel] = []

    /// Other classes' commits count too: start every test from zero.
    override func setUp() {
        super.setUp()
        EditorViewModel.TouchSearchDebug.reset()
        EditorViewModel.MeshCommitDebug.reset()
    }

    override func tearDown() {
        waitUntil("work ends") {
            EditorViewModel.TouchSearchDebug.counts.all == EditorViewModel.TouchSearchDebug.searchesEnded
                && EditorViewModel.MeshCommitDebug.counts.all == EditorViewModel.MeshCommitDebug.ended
                && Self.retained.allSatisfy { !$0.session.isRebuildPending }
        }
        DocumentSession.debugWarmDelaySeconds = 0
        EditorViewModel.TouchSearchDebug.reset()
        EditorViewModel.MeshCommitDebug.reset()
        EditorViewModel.RevolvePreviewDebug.reset()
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
        let project = Project(name: "Tool Commit")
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

    /// The same box without history: a mesh body.
    @discardableResult
    private func addMeshBox(_ vm: EditorViewModel, x: Double, z: Double, base: Double = 3) -> BodyID {
        let body = Body(name: "Mesh", euclidMesh: .cube(center: Vector(x, base + 2, z), size: 4), revision: 1)
        vm.session.perform(AddBodyCommand(body: body, title: "Mesh"))
        return body.id
    }

    /// World volume of a body: its solid when it has one, else its mesh.
    private func volume(_ vm: EditorViewModel, _ id: BodyID) throws -> Double {
        let body = try XCTUnwrap(vm.session.document.body(with: id))
        if let brep = body.brep { return OCCTKernel.volume(brep) }
        return KernelOps.volume(of: body.euclidMesh().transformed(by: body.transform.euclid))
    }

    private func waitDone(_ vm: EditorViewModel) {
        waitUntil("done") { vm.toolContext == nil && !vm.session.isRebuildPending }
    }

    private func waitSearched() {
        waitUntil("the search ends") { EditorViewModel.TouchSearchDebug.searchesEnded == 1 }
    }

    private func undoCount(_ vm: EditorViewModel) -> Int { vm.session.undoStack.undoCommands.count }

    private func up(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), -20, Float(z)), direction: SIMD3(0, 1, 0))
    }

    private func down(_ x: Double, _ z: Double) -> Ray {
        Ray(origin: SIMD3(Float(x), 20, Float(z)), direction: SIMD3(0, -1, 0))
    }

    private func addSketch(_ vm: EditorViewModel, _ plane: SketchPlane, _ entities: [SketchEntity]) {
        vm.session.perform(AddSketchCommand(sketch: Sketch(name: "S", plane: plane, entities: entities)))
    }

    private enum Tool: CaseIterable { case extrude, sweep, loft }

    /// The 160 tool armed and ready for Done.
    private func arm(_ tool: Tool, _ vm: EditorViewModel) throws {
        switch tool {
        case .extrude:
            break
        case .sweep:
            addSketch(vm, SketchPlane(origin: SIMD3(0, 0, -2), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0)),
                      [.line(id: UUID(), a: SIMD2(2, 0), b: SIMD2(2, 10))])
        case .loft:
            addSketch(vm, .offsetGround(z: 10), [.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(4, 4))])
        }
        addSketch(vm, .ground, [.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(4, 4))])
        vm.startExtrude(with: try XCTUnwrap(vm.profileHit(ray: up(2, -2))))
        switch tool {
        case .extrude:
            vm.setExtrudeDistance(10)
        case .sweep:
            vm.beginSweepPathPick()
            vm.handle(.tap(ray: Ray(origin: SIMD3(2, 5, 20), direction: SIMD3(0, 0, -1))))
            guard case .sweep = vm.toolContext?.kind else { return XCTFail("no path") }
            // The exact sweep is built off the main actor.
            waitUntil("the sweep is built") { vm.toolContext?.preview != nil }
        case .loft:
            vm.beginLoftProfilePick()
            vm.handle(.tap(ray: down(2, -2)))
            XCTAssertEqual(vm.toolContext?.loftSections.count, 2)
            // The exact loft is built off the main actor.
            waitUntil("the loft is built") { vm.toolContext?.preview != nil }
        }
        XCTAssertNotNil(vm.toolContext?.preview)
    }

    /// Revolve armed at 90° about the ground line u = 0: the 10 x 10 square
    /// u 5…15, v 0…10 (Pappus: 100 · 2π · 10 · ¼).
    private func armRevolve(_ vm: EditorViewModel) throws {
        let sketch = Sketch(name: "S", plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(5, 0), max: SIMD2(15, 10)),
            .line(id: UUID(), a: SIMD2(0, -5), b: SIMD2(0, 15)),
        ])
        vm.session.perform(AddSketchCommand(sketch: sketch))
        vm.startExtrude(with: try XCTUnwrap(vm.profileHit(ray: down(10, -5))))
        vm.beginRevolveAxisPick()
        vm.handle(.tap(ray: down(0, -5)))
        XCTAssertEqual(vm.toolContext?.angle, 360)
        vm.setRevolveAngle(90)
        waitUntil("exact 90 lands") {
            vm.revolvePreviewJobs.isIdle && vm.toolContext?.preview?.brep != nil
                && vm.revolveExact?.input.angle == 90
        }
    }

    private let revolveVolume = 100 * 2 * Double.pi * 10 / 4

    // MARK: The mesh boolean, off the main actor

    /// The box (x 1…3, y 3…5, z -3…-1) lies inside the tool: the replay
    /// and the mesh both leave nothing, and nothing is recorded.
    func testAReplayThatFailsFallsBackOffTheMainActor() throws {
        for tool in Tool.allCases {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let box = addBox(vm, x: 2, z: -2, side: 2, height: 2)
            try arm(tool, vm)
            let depth = undoCount(vm)
            vm.setBooleanOverride(.subtract)
            vm.commitTool()
            waitUntil("refused") { vm.errorMessage != nil && !vm.session.isRebuildPending }
            XCTAssertEqual(EditorViewModel.MeshCommitDebug.counts.all, 1, "\(tool)")
            XCTAssertEqual(EditorViewModel.MeshCommitDebug.counts.main, 0, "\(tool)")
            XCTAssertEqual(try volume(vm, box), 8, accuracy: 1e-6, "\(tool)")
            XCTAssertEqual(vm.session.document.features.nodes.count, 1, "\(tool): only the box")
            XCTAssertEqual(undoCount(vm), depth, "\(tool)")
            XCTAssertFalse(vm.session.undoStack.canRedo, "\(tool)")
            XCTAssertFalse(vm.isComputingFaceCommit, "\(tool)")
            if tool == .extrude {
                XCTAssertNotNil(vm.toolContext, "the kernel's refusal keeps the tool")
            } else {
                XCTAssertNil(vm.toolContext, "\(tool): nothing left to cut closes it")
                XCTAssertEqual(vm.errorMessage, L("The cut removed the entire body."), "\(tool)")
            }
        }
    }

    func testSubtractThroughAnOwnedAndAMeshBodyIsOneStep() throws {
        for tool in Tool.allCases {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let owned = addBox(vm, x: 4, z: -2), mesh = addMeshBox(vm, x: 0, z: -2)
            try arm(tool, vm)
            let depth = undoCount(vm)
            vm.setBooleanOverride(.subtract)
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(EditorViewModel.MeshCommitDebug.counts.main, 0, "\(tool)")
            XCTAssertGreaterThanOrEqual(EditorViewModel.MeshCommitDebug.counts.all, 1, "\(tool)")
            for id in [owned, mesh] { XCTAssertEqual(try volume(vm, id), 32, accuracy: 0.05, "\(tool)") }
            XCTAssertNotNil(vm.session.document.body(with: owned)?.brep, "\(tool): replayed")
            XCTAssertEqual(undoCount(vm), depth + 1, "\(tool)")
            vm.session.undo()
            waitUntil("undone") { !vm.session.isRebuildPending }
            for id in [owned, mesh] { XCTAssertEqual(try volume(vm, id), 64, accuracy: 0.05, "\(tool)") }
            vm.session.redo()
            waitUntil("redone") { !vm.session.isRebuildPending }
            for id in [owned, mesh] { XCTAssertEqual(try volume(vm, id), 32, accuracy: 0.05, "\(tool)") }
        }
    }

    func testSubtractThroughTwoMeshBodiesIsOneStep() throws {
        for tool in Tool.allCases {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let a = addMeshBox(vm, x: 4, z: -2), b = addMeshBox(vm, x: 0, z: -2)
            try arm(tool, vm)
            let depth = undoCount(vm)
            vm.setBooleanOverride(.subtract)
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(EditorViewModel.MeshCommitDebug.counts.main, 0, "\(tool)")
            for id in [a, b] { XCTAssertEqual(try volume(vm, id), 32, accuracy: 0.05, "\(tool)") }
            XCTAssertEqual(undoCount(vm), depth + 1, "\(tool)")
            vm.session.undo()
            waitUntil("undone") { !vm.session.isRebuildPending }
            for id in [a, b] { XCTAssertEqual(try volume(vm, id), 64, accuracy: 0.05, "\(tool)") }
        }
    }

    func testSubtractThroughTwoOwnedBodiesReplaysWithoutTheMesh() throws {
        for tool in Tool.allCases {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2), b = addBox(vm, x: 0, z: -2)
            try arm(tool, vm)
            let depth = undoCount(vm)
            vm.setBooleanOverride(.subtract)
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(EditorViewModel.MeshCommitDebug.counts.all, 0, "\(tool)")
            for id in [a, b] {
                XCTAssertNotNil(vm.session.document.body(with: id)?.brep, "\(tool)")
                XCTAssertEqual(try volume(vm, id), 32, accuracy: 1e-3, "\(tool)")
            }
            XCTAssertEqual(undoCount(vm), depth + 1, "\(tool)")
        }
    }

    // MARK: The card

    func testTheCardStaysUpThroughTheReplay() throws {
        for tool in Tool.allCases {
            for override in [BooleanOverride.auto, .newBody] {
                EditorViewModel.TouchSearchDebug.reset()
                let vm = try makeViewModel()
                addBox(vm, x: 4, z: -2)
                try arm(tool, vm)
                vm.setBooleanOverride(override)
                DocumentSession.debugWarmDelaySeconds = 0.5
                vm.commitTool()
                if override == .auto { waitSearched() }
                XCTAssertTrue(vm.isComputingFaceCommit, "\(tool) \(override)")
                XCTAssertFalse(vm.isComputingRevolveCommit, "\(tool) \(override)")
                waitDone(vm)
                DocumentSession.debugWarmDelaySeconds = 0
                XCTAssertFalse(vm.isComputingFaceCommit, "\(tool) \(override)")
                XCTAssertEqual(vm.session.document.features.nodes.count, 2, "\(tool) \(override)")
            }
        }
    }

    func testRevolvesCardStaysUpThroughTheReplay() throws {
        for override in [BooleanOverride.auto, .newBody] {
            EditorViewModel.TouchSearchDebug.reset()
            let vm = try makeViewModel()
            // x 13…17, y -2…2, z -7…-3: across the ring's outer wall.
            addBox(vm, x: 15, z: -5, base: -2)
            try armRevolve(vm)
            vm.setBooleanOverride(override)
            DocumentSession.debugWarmDelaySeconds = 0.5
            vm.commitTool()
            if override == .auto { waitSearched() }
            XCTAssertTrue(vm.isComputingRevolveCommit, "\(override)")
            XCTAssertFalse(vm.isComputingFaceCommit, "\(override)")
            waitDone(vm)
            DocumentSession.debugWarmDelaySeconds = 0
            XCTAssertFalse(vm.isComputingRevolveCommit, "\(override)")
            XCTAssertEqual(vm.session.document.features.nodes.count, 2, "\(override)")
        }
    }

    // MARK: Cancel

    func testCancelDuringTheReplayRecordsNothingAndDoneThenWorks() throws {
        for tool in Tool.allCases {
            EditorViewModel.TouchSearchDebug.reset()
            let vm = try makeViewModel()
            let a = addBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            let depth = undoCount(vm)
            DocumentSession.debugWarmDelaySeconds = 0.5
            vm.commitTool()
            waitSearched()
            XCTAssertTrue(vm.isComputingFaceCommit, "\(tool)")
            vm.cancelFaceCommit()
            XCTAssertFalse(vm.isComputingFaceCommit, "\(tool): the card goes at once")
            XCTAssertFalse(vm.session.isRebuildPending, "\(tool)")
            XCTAssertNotNil(vm.toolContext?.preview, "\(tool): the tool and its preview stay")
            XCTAssertEqual(vm.session.document.features.nodes.count, 1, "\(tool)")
            XCTAssertEqual(vm.session.document.bodies.count, 1, "\(tool)")
            XCTAssertEqual(undoCount(vm), depth, "\(tool)")
            DocumentSession.debugWarmDelaySeconds = 0
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(try volume(vm, a), 192, accuracy: 1e-3, "\(tool)")
        }
    }

    func testCancelDuringRevolvesReplayRecordsNothingAndDoneThenWorks() throws {
        let vm = try makeViewModel()
        try armRevolve(vm)
        vm.setBooleanOverride(.newBody)
        let depth = undoCount(vm)
        DocumentSession.debugWarmDelaySeconds = 0.5
        vm.commitTool()
        XCTAssertTrue(vm.isComputingRevolveCommit)
        vm.cancelRevolveCommit()
        XCTAssertFalse(vm.isComputingRevolveCommit, "the card goes at once")
        XCTAssertFalse(vm.session.isRebuildPending)
        XCTAssertNotNil(vm.toolContext?.preview, "the tool and its preview stay")
        XCTAssertTrue(vm.session.document.bodies.isEmpty)
        XCTAssertTrue(vm.session.document.features.nodes.isEmpty)
        XCTAssertEqual(undoCount(vm), depth)
        DocumentSession.debugWarmDelaySeconds = 0
        vm.commitTool()
        waitDone(vm)
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        XCTAssertEqual(try volume(vm, body.id), revolveVolume, accuracy: revolveVolume * 1e-3)
    }

    func testCancelDuringTheMeshBooleanRecordsNothingAndDoneThenWorks() throws {
        for tool in Tool.allCases {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let mesh = addMeshBox(vm, x: 4, z: -2)
            let revision = vm.session.document.body(with: mesh)?.meshRevision
            try arm(tool, vm)
            let depth = undoCount(vm)
            EditorViewModel.MeshCommitDebug.delay = 5
            vm.commitTool()
            waitUntil("the boolean starts") { EditorViewModel.MeshCommitDebug.counts.all == 1 }
            XCTAssertTrue(vm.isComputingFaceCommit, "\(tool)")
            vm.cancelFaceCommit()
            XCTAssertFalse(vm.isComputingFaceCommit, "\(tool): the card goes at once")
            XCTAssertFalse(vm.session.isRebuildPending, "\(tool)")
            XCTAssertNotNil(vm.toolContext?.preview, "\(tool)")
            waitUntil("the boolean ends") { EditorViewModel.MeshCommitDebug.ended == 1 }
            XCTAssertEqual(vm.session.document.body(with: mesh)?.meshRevision, revision, "\(tool)")
            XCTAssertEqual(vm.session.document.bodies.count, 1, "\(tool)")
            XCTAssertEqual(undoCount(vm), depth, "\(tool)")
            XCTAssertNil(vm.errorMessage, "\(tool)")
            EditorViewModel.MeshCommitDebug.delay = 0
            vm.commitTool()
            waitDone(vm)
            XCTAssertEqual(try volume(vm, mesh), 192, accuracy: 0.05, "\(tool)")
            XCTAssertEqual(EditorViewModel.MeshCommitDebug.counts.main, 0, "\(tool)")
        }
    }

    /// Cancel from the tool's own button stops the Done; closing the tool
    /// because the person moved on keeps it.
    func testTheToolsCancelStopsTheDoneAndMovingOnKeepsIt() throws {
        for tool in Tool.allCases {
            for movesOn in [false, true] {
                EditorViewModel.TouchSearchDebug.reset()
                let vm = try makeViewModel()
                let a = addBox(vm, x: 4, z: -2)
                try arm(tool, vm)
                DocumentSession.debugWarmDelaySeconds = 0.5
                vm.commitTool()
                waitSearched()
                XCTAssertTrue(vm.isComputingFaceCommit, "\(tool)")
                if movesOn { vm.cancelTool() } else { vm.cancelToolFromPill() }
                // Sweep and Loft are still picking: the pill's Cancel steps
                // back to Extrude, which stops the Done the same way.
                if movesOn || tool == .extrude { XCTAssertNil(vm.toolContext, "\(tool) \(movesOn)") }
                XCTAssertFalse(vm.isComputingFaceCommit, "\(tool) \(movesOn)")
                waitUntil("settled") { !vm.session.isRebuildPending }
                DocumentSession.debugWarmDelaySeconds = 0
                XCTAssertEqual(vm.session.document.features.nodes.count, movesOn ? 2 : 1, "\(tool) \(movesOn)")
                XCTAssertEqual(try volume(vm, a), movesOn ? 192 : 64, accuracy: 1e-3, "\(tool) \(movesOn)")
            }
        }
    }

    // MARK: Undo

    func testUndoDuringTheReplay() throws {
        for tool in Tool.allCases {
            for cancels in [true, false] {
                EditorViewModel.TouchSearchDebug.reset()
                let vm = try makeViewModel()
                let a = addBox(vm, x: 4, z: -2)
                try arm(tool, vm)
                DocumentSession.debugWarmDelaySeconds = 0.5
                vm.commitTool()
                waitSearched()
                vm.undo()
                if cancels { vm.cancelFaceCommit() }
                waitUntil("settled") { !vm.session.isRebuildPending }
                DocumentSession.debugWarmDelaySeconds = 0
                XCTAssertEqual(vm.session.document.features.nodes.count, 1, "\(tool) \(cancels)")
                XCTAssertEqual(try volume(vm, a), 64, accuracy: 1e-6, "\(tool) \(cancels): the box is there")
                XCTAssertEqual(vm.session.undoStack.canRedo, !cancels, "\(tool) \(cancels)")
            }
        }
    }

    func testUndoDuringTheMeshBooleanTakesBackItsStep() throws {
        for tool in Tool.allCases {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let earlier = addBox(vm, x: 40, z: 40)
            let mesh = addMeshBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            let depth = undoCount(vm)
            EditorViewModel.MeshCommitDebug.delay = 0.5
            vm.commitTool()
            waitUntil("the boolean starts") { EditorViewModel.MeshCommitDebug.counts.all == 1 }
            vm.undo()
            waitUntil("settled") { !vm.session.isRebuildPending }
            XCTAssertEqual(undoCount(vm), depth, "\(tool)")
            XCTAssertTrue(vm.session.undoStack.canRedo, "\(tool)")
            XCTAssertEqual(try volume(vm, mesh), 64, accuracy: 0.05, "\(tool)")
            XCTAssertNotNil(vm.session.document.body(with: earlier), "\(tool): the older step stays")
        }
    }

    // MARK: Leaving the design

    private func savedVolume(_ vm: EditorViewModel, _ id: BodyID) throws -> Double {
        let project = vm.session.project
        let reader = DocumentSession(project: project, modelContext: try XCTUnwrap(project.modelContext))
        defer { reader.close() }
        XCTAssertFalse(reader.isReadOnly, "the design was given up")
        return KernelOps.volume(of: try XCTUnwrap(reader.document.body(with: id)).euclidMesh())
    }

    /// Home while the search, the replay or the mesh boolean runs: the
    /// design is given up only once the result is in and saved.
    func testLeavingWhileDoneComputesSavesItsResult() throws {
        for tool in Tool.allCases {
            for owned in [true, false] {
                EditorViewModel.MeshCommitDebug.reset()
                let vm = try makeViewModel()
                let id = owned ? addBox(vm, x: 4, z: -2) : addMeshBox(vm, x: 4, z: -2)
                try arm(tool, vm)
                vm.setBooleanOverride(.subtract)
                DocumentSession.debugWarmDelaySeconds = 0.3
                EditorViewModel.MeshCommitDebug.delay = 0.3
                vm.commitTool()
                XCTAssertTrue(vm.isComputingCommit, "\(tool)")
                vm.session.save()
                var recorded = 0
                vm.close { recorded += 1 }
                XCTAssertEqual(recorded, 0, "\(tool)")
                XCTAssertFalse(vm.session.isReadOnly, "\(tool)")
                waitUntil("closed") { vm.session.isReadOnly }
                DocumentSession.debugWarmDelaySeconds = 0
                XCTAssertEqual(recorded, 1, "\(tool)")
                XCTAssertEqual(try savedVolume(vm, id), 32, accuracy: 0.05, "\(tool), owned: \(owned)")
            }
        }
    }

    /// Home while Sweep's Done still waits for its exact solid.
    func testLeavingWhileSweepWaitsForItsSolidSavesItsResult() throws {
        let vm = try makeViewModel()
        let id = addBox(vm, x: 4, z: -2)
        EditorViewModel.SweepPreviewDebug.buildDelay = 0.5
        defer { EditorViewModel.SweepPreviewDebug.buildDelay = 0 }
        addSketch(vm, SketchPlane(origin: SIMD3(0, 0, -2), xAxis: SIMD3(1, 0, 0), yAxis: SIMD3(0, 1, 0)),
                  [.line(id: UUID(), a: SIMD2(2, 0), b: SIMD2(2, 10))])
        addSketch(vm, .ground, [.rect(id: UUID(), min: SIMD2(0, 0), max: SIMD2(4, 4))])
        vm.startExtrude(with: try XCTUnwrap(vm.profileHit(ray: up(2, -2))))
        vm.beginSweepPathPick()
        vm.handle(.tap(ray: Ray(origin: SIMD3(2, 5, 20), direction: SIMD3(0, 0, -1))))
        vm.setBooleanOverride(.subtract)
        vm.commitTool()
        XCTAssertTrue(vm.sweepPreviewSession.isComputingCommit, "waiting for the solid")
        vm.close {}
        XCTAssertFalse(vm.session.isReadOnly)
        waitUntil("closed") { vm.session.isReadOnly }
        XCTAssertEqual(try savedVolume(vm, id), 32, accuracy: 0.05)
    }

    /// Opened again before the result lands: the same editor, still writable.
    func testOpeningAgainWhileDoneComputesKeepsTheEditor() throws {
        let vm = try makeViewModel()
        let mesh = addMeshBox(vm, x: 4, z: -2)
        try arm(.extrude, vm)
        vm.setBooleanOverride(.subtract)
        EditorViewModel.MeshCommitDebug.delay = 0.3
        vm.commitTool()
        vm.close { XCTFail("open again") }
        XCTAssertTrue(EditorViewModel.reopenClosing(vm.session.project) === vm)
        XCTAssertNil(EditorViewModel.reopenClosing(vm.session.project), "once")
        waitDone(vm)
        XCTAssertFalse(vm.session.isReadOnly)
        XCTAssertEqual(try volume(vm, mesh), 32, accuracy: 0.05)
        vm.close {}
        XCTAssertTrue(vm.session.isReadOnly, "nothing computing: closed at once")
    }

    /// Deleted from the gallery while its Done computes: nothing is written.
    func testDeletingTheDesignWhileDoneComputesSavesNothing() throws {
        let vm = try makeViewModel()
        addMeshBox(vm, x: 4, z: -2)
        try arm(.extrude, vm)
        EditorViewModel.MeshCommitDebug.delay = 0.3
        vm.session.save()
        vm.commitTool()
        vm.close { XCTFail("nothing to record") }
        let context = try XCTUnwrap(vm.session.project.modelContext)
        context.delete(vm.session.project)
        try context.save()
        waitUntil("closed") { vm.session.isReadOnly }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Project>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PersistedBody>()), 0)
    }

    // MARK: A drag meanwhile

    /// A body dragged by the gizmo while the boolean computes: the result
    /// lands after the drag, on the body where it was dropped.
    func testABodyDraggedDuringTheMeshBooleanIsCutWhereItIsDropped() throws {
        let vm = try makeViewModel()
        let mesh = addMeshBox(vm, x: 4, z: -2)
        try arm(.extrude, vm)
        EditorViewModel.MeshCommitDebug.delay = 0.2
        vm.commitTool()
        waitUntil("the boolean starts") { EditorViewModel.MeshCommitDebug.counts.all == 1 }
        let depth = undoCount(vm)
        vm.moveBefore = [mesh: .identity]
        var moved = Transform3D.identity
        moved.translation = SIMD3(1, 0, 0)
        vm.session.preview { document in
            if let index = document.bodyIndex(of: mesh) { document.bodies[index].transform = moved }
        }
        waitUntil("the boolean ends") { EditorViewModel.MeshCommitDebug.ended == 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(undoCount(vm), depth, "held")
        vm.endMove()
        waitDone(vm)
        XCTAssertEqual(try volume(vm, mesh), 208, accuracy: 0.05)
        XCTAssertEqual(undoCount(vm), depth + 2, "move, extrude")
        vm.session.undo()
        XCTAssertEqual(try volume(vm, mesh), 64, accuracy: 0.05)
        XCTAssertEqual(vm.session.document.body(with: mesh)?.transform, moved)
    }

    /// Rotate around Axis previews in the document until Apply or Cancel: the
    /// result waits for either, and an Undo closes the tool to get to it.
    func testRotateAroundAxisHoldsTheMeshBoolean() throws {
        enum End: CaseIterable { case cancel, apply, undo }
        for end in End.allCases {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let mesh = addMeshBox(vm, x: 4, z: -2)
            try arm(.extrude, vm)
            vm.setBooleanOverride(.subtract)
            EditorViewModel.MeshCommitDebug.delay = 0.2
            vm.commitTool()
            waitUntil("the boolean starts") { EditorViewModel.MeshCommitDebug.counts.all == 1 }
            let depth = undoCount(vm)
            vm.selection = [mesh]
            vm.beginRotateTool()
            vm.setRotateWorldAxis(.y)
            vm.setRotateAngle(90)
            waitUntil("the boolean ends") { EditorViewModel.MeshCommitDebug.ended == 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertEqual(undoCount(vm), depth, "held")
            switch end {
            case .cancel: vm.cancelRotateAxis()
            case .apply: vm.commitRotateAxis()
            case .undo: vm.undo()
            }
            waitUntil("settled") { !vm.session.isRebuildPending }
            XCTAssertNil(vm.rotateAxisState)
            XCTAssertNil(vm.rotateAroundAxisState)
            let transform = try XCTUnwrap(vm.session.document.body(with: mesh)).transform
            switch end {
            case .cancel:
                XCTAssertEqual(try volume(vm, mesh), 32, accuracy: 0.05)
                XCTAssertEqual(transform, .identity)
                XCTAssertEqual(undoCount(vm), depth + 1)
            case .apply:
                // Turned out of the tool's way before the cut: whole, and turned once.
                XCTAssertEqual(try volume(vm, mesh), 64, accuracy: 0.05)
                let bounds = EditorViewModel.worldBounds(of: try XCTUnwrap(vm.session.document.body(with: mesh)))
                XCTAssertEqual(bounds.min.x, -4, accuracy: 1e-3)
                XCTAssertEqual(bounds.max.x, 0, accuracy: 1e-3)
                XCTAssertEqual(bounds.min.z, -6, accuracy: 1e-3)
                XCTAssertEqual(bounds.max.z, -2, accuracy: 1e-3)
            case .undo:
                XCTAssertEqual(try volume(vm, mesh), 64, accuracy: 0.05)
                XCTAssertEqual(transform, .identity)
                XCTAssertEqual(undoCount(vm), depth)
            }
        }
    }

    /// Home with an angle set in Rotate around Axis but not applied: the tool
    /// closes, and neither the design nor a landing cut has the rotation.
    func testLeavingDropsAnUnappliedRotation() throws {
        for computing in [true, false] {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let mesh = addMeshBox(vm, x: 4, z: -2)
            if computing {
                try arm(.extrude, vm)
                vm.setBooleanOverride(.subtract)
                EditorViewModel.MeshCommitDebug.delay = 0.2
                vm.commitTool()
                waitUntil("the boolean starts") { EditorViewModel.MeshCommitDebug.counts.all == 1 }
            }
            vm.selection = [mesh]
            vm.beginRotateTool()
            vm.setRotateWorldAxis(.y)
            vm.setRotateAngle(90)
            let turned = try XCTUnwrap(vm.session.document.body(with: mesh)).transform
            XCTAssertEqual(turned, .identity, "preview must not mutate the document")
            vm.session.save()
            vm.close {}
            XCTAssertNil(vm.rotateAxisState)
            XCTAssertNil(vm.rotateAroundAxisState)
            waitUntil("closed") { vm.session.isReadOnly }
            XCTAssertEqual(try savedVolume(vm, mesh), computing ? 32 : 64, accuracy: 0.05)
            let saved = DocumentSession(project: vm.session.project,
                                        modelContext: try XCTUnwrap(vm.session.project.modelContext))
            defer { saved.close() }
            XCTAssertEqual(try XCTUnwrap(saved.document.body(with: mesh)).transform, .identity)
        }
    }

    // MARK: A target that changes meanwhile

    func testATargetMovedDuringTheMeshBooleanIsCutWhereItIsNow() throws {
        for tool in Tool.allCases {
            EditorViewModel.MeshCommitDebug.reset()
            let vm = try makeViewModel()
            let mesh = addMeshBox(vm, x: 4, z: -2)
            try arm(tool, vm)
            EditorViewModel.MeshCommitDebug.delay = 0.5
            vm.commitTool()
            waitUntil("the boolean starts") { EditorViewModel.MeshCommitDebug.counts.all == 1 }
            vm.session.perform(RenameItemCommand(item: .body(mesh), before: "Mesh", after: "Renamed"))
            var moved = Transform3D.identity
            moved.translation = SIMD3(1, 0, 0)
            vm.session.perform(TransformBodiesCommand(before: [mesh: .identity], after: [mesh: moved]))
            waitDone(vm)
            XCTAssertEqual(EditorViewModel.MeshCommitDebug.counts.all, 2, "\(tool): made again")
            XCTAssertEqual(vm.session.document.body(with: mesh)?.name, "Renamed", "\(tool)")
            // x 3…7 now: 160 + 64 - 16.
            XCTAssertEqual(try volume(vm, mesh), 208, accuracy: 0.05, "\(tool)")
        }
    }
}
#endif
