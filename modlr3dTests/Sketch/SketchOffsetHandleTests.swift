//
//  SketchOffsetHandleTests.swift
//  modlr3dTests
//
//  Offset Edge rework: chain picks, single-chain validation, the distance
//  arrow's placement / normal, drag → signed distance, the failure state, and
//  Done / Cancel through the view model.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class SketchOffsetHandleTests: XCTestCase {
    private static var retained: [EditorViewModel] = []
    private var savedSnapToGrid: Bool?

    override func tearDown() {
        if let savedSnapToGrid {
            AppSettings.shared.snapToGrid = savedSnapToGrid
            self.savedSnapToGrid = nil
        }
        super.tearDown()
    }

    // MARK: - Pure geometry

    private func square() -> [SketchEntity] {
        let c: [SIMD2<Double>] = [SIMD2(0, 0), SIMD2(10, 0), SIMD2(10, 10), SIMD2(0, 10)]
        return c.indices.map { .line(id: UUID(), a: c[$0], b: c[($0 + 1) % 4]) }
    }

    func testSingleChainAcceptsOneLoopAndRejectsTwo() {
        let sq = square()
        let far = SketchEntity.line(id: UUID(), a: SIMD2(50, 50), b: SIMD2(60, 50))
        let all = sq + [far]
        XCTAssertTrue(SketchOffsetHandle.formsSingleChain([sq[0].id, sq[2].id], in: all))
        XCTAssertFalse(SketchOffsetHandle.formsSingleChain([sq[0].id, far.id], in: all))
        XCTAssertFalse(SketchOffsetHandle.formsSingleChain([], in: all))
    }

    /// A closed square: positive grows outward, so on the bottom edge the
    /// arrow points down (-y), planted where the tap projects onto the edge.
    func testPlacementOnALineOfAClosedLoopPointsOutward() throws {
        let sq = square()
        let p = try XCTUnwrap(SketchOffsetHandle.placement(for: sq, near: SIMD2(4, 0.3)))
        XCTAssertEqual(p.anchor.x, 4, accuracy: 1e-6)
        XCTAssertEqual(p.anchor.y, 0, accuracy: 1e-6)
        XCTAssertEqual(p.normal.x, 0, accuracy: 1e-3)
        XCTAssertEqual(p.normal.y, -1, accuracy: 1e-3)
        // The tip sits on the offset curve the kernel builds.
        let offset = KernelOps.offsetSketchEntities(sq, by: 2)
        let tip = p.tip(distance: 2)
        let d = offset.map { SketchHitTester.distance(from: tip, to: $0) }.min() ?? .infinity
        XCTAssertEqual(d, 0, accuracy: 1e-6)
    }

    /// An arc: positive distance grows the radius, so the normal is radial.
    func testPlacementOnAnArcIsRadial() throws {
        let arc = SketchEntity.arc(id: UUID(), center: .zero, radius: 5, startAngle: 0, endAngle: .pi / 2)
        let mid = try XCTUnwrap(SketchOffsetHandle.midpoint(of: [arc]))
        XCTAssertEqual(simd_length(mid), 5, accuracy: 1e-9)
        let p = try XCTUnwrap(SketchOffsetHandle.placement(for: [arc], near: mid))
        let radial = simd_normalize(mid)
        XCTAssertEqual(simd_dot(p.normal, radial), 1, accuracy: 1e-3)
        XCTAssertEqual(simd_length(p.tip(distance: 1)), 6, accuracy: 1e-3)
    }

    func testDragMapsToSignedDistanceFlipsAndSnaps() {
        let placement = SketchOffsetHandle.Placement(anchor: .zero, normal: SIMD2(0, 1))
        let identity: (Double) -> Double = { $0 }
        // Along the normal: grows; sideways motion is ignored.
        XCTAssertEqual(SketchOffsetHandle.draggedDistance(
            start: 1, grab: SIMD2(0, 1), current: SIMD2(7, 3.5), placement: placement, snap: identity), 3.5,
            accuracy: 1e-12)
        // Crossing the source flips the side.
        XCTAssertEqual(SketchOffsetHandle.draggedDistance(
            start: 1, grab: SIMD2(0, 1), current: SIMD2(0, -2.25), placement: placement, snap: identity), -2.25,
            accuracy: 1e-12)
        // Snapped through the given rule.
        let snap: (Double) -> Double = { GridScale.snap($0, step: 1) }
        XCTAssertEqual(SketchOffsetHandle.draggedDistance(
            start: 1, grab: SIMD2(0, 1), current: SIMD2(0, -2.3), placement: placement, snap: snap), -2,
            accuracy: 1e-12)
    }

    /// The grab zone is what the overlay draws: the dotted anchor→tip guide
    /// plus the filled double arrow (the extrude arrow's outline, 2 *
    /// `arrowHalfLengthPoints` long) centred on the tip.
    func testHitDistanceCoversTheDrawnArrowAndShaft() {
        let placement = SketchOffsetHandle.Placement(anchor: SIMD2(0, 0), normal: SIMD2(0, 1))
        let wpp = 0.1 // 30 pt half-arrow = 3 mm
        func d(_ p: SIMD2<Double>) -> Double {
            SketchOffsetHandle.hitDistance(from: p, placement: placement, distance: 1, worldPerPoint: wpp)
        }
        XCTAssertEqual(d(SIMD2(0, 0.5)), 0, accuracy: 1e-12)   // on the guide
        XCTAssertEqual(d(SIMD2(0, 3.9)), 0, accuracy: 1e-12)   // outer arrowhead (tip 1 + 2.9)
        XCTAssertEqual(d(SIMD2(0, -1.9)), 0, accuracy: 1e-12)  // inner arrowhead, past the anchor
        XCTAssertEqual(d(SIMD2(0, 6)), 2, accuracy: 1e-12)     // beyond the drawn end (1 + 3)
        // The head is as wide as drawn: inside across the head, outside past it.
        XCTAssertEqual(d(SIMD2(1.0, 2.6)), 0, accuracy: 1e-12)
        XCTAssertGreaterThan(d(SIMD2(3, 2.6)), 0.5)
        // The span scales with zoom: same point, closer camera, now outside.
        XCTAssertEqual(SketchOffsetHandle.hitDistance(
            from: SIMD2(0, 3.9), placement: placement, distance: 1, worldPerPoint: 0.01), 2.6, accuracy: 1e-12)
    }

    // MARK: - View model

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Offset handle")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        return vm
    }

    private func ray(_ vm: EditorViewModel, _ p: SIMD2<Double>) -> Ray {
        let plane = vm.activeSketch!.plane
        return Ray(origin: SIMD3<Float>(plane.toWorld(p) + plane.normal * 10),
                   direction: SIMD3<Float>(-plane.normal))
    }

    /// A sketch holding a 10 mm square plus a separate line far away.
    private func sketchWithSquare(_ vm: EditorViewModel) -> (square: [SketchEntity], far: SketchEntity) {
        vm.startSketch(tool: .line)
        vm.handle(.tap(ray: Ray(origin: SIMD3(50, 10, 50), direction: SIMD3(0, -1, 0))))
        guard case .sketching(let id, _) = vm.mode else {
            XCTFail("not sketching")
            return ([], .line(id: UUID(), a: .zero, b: .zero))
        }
        let sq = square()
        let far = SketchEntity.line(id: UUID(), a: SIMD2(50, 50), b: SIMD2(60, 50))
        vm.session.perform(AddSketchEntitiesCommand(sketchID: id, entities: sq + [far], title: "Seed"))
        return (sq, far)
    }

    func testChainIsTheDefaultAndATapTakesTheWholeChain() throws {
        let vm = try makeViewModel()
        let (sq, far) = sketchWithSquare(vm)
        vm.startSketch(tool: .offset)
        XCTAssertEqual(vm.sketchOffsetType, .chain)
        XCTAssertFalse(vm.hasSketchOffsetSource)

        XCTAssertTrue(vm.handleSketchOffsetTap(ray: ray(vm, SIMD2(5, 0))))
        XCTAssertEqual(Set(vm.sketchOffsetSourceEntities.map(\.id)), Set(sq.map(\.id)))
        let handle = try XCTUnwrap(vm.sketchOffsetHandle)
        XCTAssertEqual(handle.anchor.x, 5, accuracy: 1e-6)
        XCTAssertFalse(vm.sketchOffsetPreview.isEmpty)

        // Another chain replaces the source.
        XCTAssertTrue(vm.handleSketchOffsetTap(ray: ray(vm, SIMD2(55, 50))))
        XCTAssertEqual(vm.sketchOffsetSourceEntities.map(\.id), [far.id])
    }

    func testPreselectionBecomesTheSourceWhenArmed() throws {
        let vm = try makeViewModel()
        let (sq, _) = sketchWithSquare(vm)
        vm.startSketch(tool: nil)
        vm.selectedSketchEntityIDs = [sq[1].id]
        vm.startSketch(tool: .offset)
        XCTAssertEqual(Set(vm.sketchOffsetSourceEntities.map(\.id)), Set(sq.map(\.id)))
        XCTAssertNotNil(vm.sketchOffsetHandle)
    }

    func testNonChainPreselectionIsRejected() throws {
        let vm = try makeViewModel()
        let (sq, far) = sketchWithSquare(vm)
        vm.startSketch(tool: nil)
        vm.selectedSketchEntityIDs = [sq[1].id, far.id]
        vm.startSketch(tool: .offset)
        XCTAssertFalse(vm.hasSketchOffsetSource)
        XCTAssertNil(vm.sketchOffsetHandle)
        XCTAssertEqual(vm.notice, "Selected edges must form a single chain.")
    }

    func testHandleDragSetsSignedSnappedDistanceAndFailsTooFarInward() throws {
        savedSnapToGrid = AppSettings.shared.snapToGrid
        AppSettings.shared.snapToGrid = false
        let vm = try makeViewModel()
        _ = sketchWithSquare(vm)
        vm.startSketch(tool: .offset)
        vm.handleSketchOffsetTap(ray: ray(vm, SIMD2(5, 0)))
        // Default distance 1 outward: the tip is at (5, -1).
        XCTAssertTrue(vm.beginSketchStroke(ray: ray(vm, SIMD2(5, -1))))
        XCTAssertTrue(vm.isDraggingSketchOffsetHandle)
        vm.updateSketchStroke(ray: ray(vm, SIMD2(5, -3)))
        XCTAssertEqual(vm.sketchOffsetDistance, 3, accuracy: 1e-4)
        // Crossing the edge flips to inward.
        vm.updateSketchStroke(ray: ray(vm, SIMD2(5, 2)))
        XCTAssertEqual(vm.sketchOffsetDistance, -2, accuracy: 1e-4)
        XCTAssertFalse(vm.sketchOffsetFailed)
        // Past the square's midlines: nothing to offset.
        vm.updateSketchStroke(ray: ray(vm, SIMD2(5, 8)))
        XCTAssertTrue(vm.sketchOffsetFailed)
        XCTAssertTrue(vm.sketchOffsetPreview.isEmpty)
        XCTAssertEqual(vm.notice, "Can't offset edges at this distance.")
        XCTAssertFalse(vm.canCommitSketchOffset)
        vm.endSketchStroke(ray: ray(vm, SIMD2(5, 8)))
        XCTAssertFalse(vm.isDraggingSketchOffsetHandle)
        // A drag off the arrow does not grab it.
        XCTAssertFalse(vm.beginSketchStroke(ray: ray(vm, SIMD2(40, 40))))
    }

    /// Flipping Single↔Chain re-plants the arrow on the new expansion from
    /// the original tap point (and from the midpoint for a preselection).
    func testTypeChangeRecomputesTheHandlePlacement() throws {
        let vm = try makeViewModel()
        let (sq, _) = sketchWithSquare(vm)
        vm.startSketch(tool: .offset)
        let tap = SIMD2<Double>(10, 3)
        vm.handleSketchOffsetTap(ray: ray(vm, tap))
        XCTAssertEqual(vm.sketchOffsetSourceEntities.count, 4)
        vm.sketchOffsetType = .single
        XCTAssertEqual(vm.sketchOffsetSourceEntities.map(\.id), [sq[1].id])
        let single = try XCTUnwrap(SketchOffsetHandle.placement(for: vm.sketchOffsetSourceEntities, near: tap))
        XCTAssertEqual(vm.sketchOffsetHandle, single)
        vm.sketchOffsetType = .chain
        let chain = try XCTUnwrap(SketchOffsetHandle.placement(for: vm.sketchOffsetSourceEntities, near: tap))
        XCTAssertEqual(vm.sketchOffsetHandle, chain)
        XCTAssertEqual(chain.anchor.y, 3, accuracy: 1e-6)

        // Preselection: re-planted from the new source's midpoint.
        vm.cancelSketchOffsetSource()
        vm.startSketch(tool: nil)
        vm.selectedSketchEntityIDs = [sq[2].id]
        vm.sketchOffsetType = .single
        vm.startSketch(tool: .offset)
        XCTAssertEqual(vm.sketchOffsetSourceEntities.map(\.id), [sq[2].id])
        vm.sketchOffsetType = .chain
        let sources = vm.sketchOffsetSourceEntities
        XCTAssertEqual(sources.count, 4)
        let mid = try XCTUnwrap(SketchOffsetHandle.midpoint(of: sources))
        XCTAssertEqual(vm.sketchOffsetHandle, SketchOffsetHandle.placement(for: sources, near: mid))
    }

    func testDoneCommitsOneUndoStepAndKeepsTheToolArmed() throws {
        let vm = try makeViewModel()
        _ = sketchWithSquare(vm)
        vm.startSketch(tool: .offset)
        vm.handleSketchOffsetTap(ray: ray(vm, SIMD2(5, 0)))
        let before = vm.activeSketch!.entities.count
        let depth = vm.session.undoStack.undoCommands.count
        vm.commitSketchOffset()
        XCTAssertEqual(vm.activeSketch!.entities.count, before + 4)
        XCTAssertEqual(vm.session.undoStack.undoCommands.count, depth + 1)
        XCTAssertEqual(vm.mode.sketchTool, .offset)
        XCTAssertFalse(vm.hasSketchOffsetSource)
        XCTAssertNil(vm.sketchOffsetHandle)
    }

    func testCancelClearsTheSourceAndKeepsTheToolArmed() throws {
        let vm = try makeViewModel()
        _ = sketchWithSquare(vm)
        vm.startSketch(tool: .offset)
        vm.handleSketchOffsetTap(ray: ray(vm, SIMD2(5, 0)))
        let count = vm.activeSketch!.entities.count
        vm.cancelSketchOffsetSource()
        XCTAssertFalse(vm.hasSketchOffsetSource)
        XCTAssertTrue(vm.sketchOffsetPreview.isEmpty)
        XCTAssertNil(vm.sketchOffsetHandle)
        XCTAssertEqual(vm.mode.sketchTool, .offset)
        XCTAssertEqual(vm.activeSketch!.entities.count, count)
    }
}
