//
//  OffsetFaceVersusExtrudeTests.swift
//  modlr3dTests
//
//  The armrest lid's rim strip ends in a 6.3 mm² flat cap with a round along
//  its bottom edge (report 2026-12-09, compared with the reference app):
//  - Offset Face moves that cap along its normal and the round goes with it.
//    BRepOffset instead followed the tangent rounds over the whole part and
//    offset every face by the distance;
//  - the bar's Extrude switch adds or cuts the cap's own prism (the round
//    stays), instead of moving the face like Offset Face.
//

import XCTest
import SwiftData
import simd
@testable import modlr3d

@MainActor
final class OffsetFaceVersusExtrudeTests: XCTestCase {

    private static var retained: [AnyObject] = []
    private static let plateURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures/STEP/armrest-base-plate.step")

    private func plate() throws -> Body {
        let handle = try XCTUnwrap(OCCTKernel.readSTEP(from: Self.plateURL).first)
        return try XCTUnwrap(STEPKit.body(from: handle, name: "plate", revision: 1))
    }

    /// The strip's end cap at z = 17, facing −z.
    private func endCap(of body: Body) throws -> PlanarFace {
        let mesh = body.render
        var seen = Set<Int>()
        for t in 0..<mesh.triangleCount where !seen.contains(t) {
            guard let face = FaceTopology.planarFace(in: mesh, seedTriangle: t) else {
                seen.insert(t)
                continue
            }
            seen.formUnion(face.triangles)
            let c = KernelOps.faceCentroidPoint(face)
            if face.normal.z < -0.99, abs(c.z - 17) < 0.01, c.x < 4.5 { return face }
        }
        throw XCTSkip("no end cap at z = 17")
    }

    func testOffsetOfTheEndCapMovesOnlyTheCapAndItsRound() throws {
        let body = try plate()
        let brep = try XCTUnwrap(body.brep)
        let cap = try endCap(of: body)
        let before = OCCTKernel.volume(brep)
        let point = KernelOps.faceCentroidPoint(cap)
        let tolerance = OCCTKernel.matchTolerance(for: brep)
        // What BRepOffset alone does: every face moves, the body grows on
        // all sides — the check must turn that down.
        if case let .success(raw) = OCCTKernel.offsetFacesResult(
            brep, at: [point], distance: 2, tolerance: tolerance) {
            XCTAssertFalse(OCCTKernel.offsetMovedOnlyTheFace(
                before: brep, after: raw, face: cap, render: body.render, distance: 2))
        }
        let pushed = try OCCTKernel.pushPullResult(
            brep, face: cap, render: body.render, distance: 2).get()
        let expected = OCCTKernel.volume(pushed) - before
        // Past ~2 mm BRepOffset throws on this part; the cap still moves
        // (report 2026-12-09: "only works for about 2mm").
        for d in [2.0, -2.0, 6.0, -6.0, 15.0] {
            let moved = try OCCTKernel.checkedOffsetFacesResultWithAncestry(
                brep, at: [point], distance: d, tolerance: tolerance,
                flat: cap, render: body.render).get().handle
            XCTAssertTrue(OCCTKernel.healthReport(for: moved).isValid)
            XCTAssertEqual(OCCTKernel.volume(moved) - before, expected * d / 2,
                           accuracy: 0.05 * abs(d), "cap + its round, \(d) mm")
            XCTAssertEqual(OCCTKernel.bounds(moved)?.max.x ?? 0,
                           OCCTKernel.bounds(brep)?.max.x ?? 1, accuracy: 1e-6,
                           "the rest of the body did not move")
        }
    }

    private func editor() throws -> (EditorViewModel, Body) {
        let schema = Schema([Project.self, PersistedBody.self, PersistedSketch.self,
                             PersistedPlane.self, PersistedImage.self, PersistedSymbol.self])
        let container = try ModelContainer(for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Offset vs Extrude")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retained.append(vm)
        vm.importSTEP(data: try Data(contentsOf: Self.plateURL), fileName: "plate.step")
        let body = try XCTUnwrap(vm.session.document.bodies.first)
        return (vm, body)
    }

    /// Tap the cap from in front of it: the tool opens on Offset Face.
    private func tapCap(_ vm: EditorViewModel, _ body: Body) throws {
        let c = KernelOps.faceCentroidPoint(try endCap(of: body))
        let target = SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
        vm.mode = .idle
        vm.handle(.tap(ray: Ray(origin: target + SIMD3(0, 0, -40), direction: SIMD3(0, 0, 1))))
        guard case .faceSelected = vm.mode else { return XCTFail("got \(vm.mode)") }
    }

    func testTappedCapOffsetsWithoutGrowingTheWholeBody() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        XCTAssertEqual(vm.toolOutline?.offsetFace, true)
        vm.setExtrudeDistance(2)
        vm.commitTool()
        let after = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id }?.brep)
        let added = OCCTKernel.volume(after) - before
        XCTAssertGreaterThan(added, 6.29 * 2, "the cap's prism and more: the round came along")
        XCTAssertLessThan(added, 6.29 * 2 * 1.5, "not the whole body offset")
    }

    func testExtrudeSwitchCutsTheCapsPrismAndPreviewsTheCutBody() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        vm.setExtrudeDistance(-2)
        let context = try XCTUnwrap(vm.toolContext)
        // the reference app's preview: the cut body, the old shape ghosted behind it.
        XCTAssertTrue(context.previewReplacesSource, "the result replaces the body")
        let shown = try XCTUnwrap(context.preview?.brep)
        XCTAssertEqual(before - OCCTKernel.volume(shown), 6.29 * 2, accuracy: 0.2,
                       "the preview is what the commit keeps")
        let box = try XCTUnwrap(context.prismTool?.render.localAABB)
        XCTAssertEqual(Double(box.max.z - box.min.z), 2, accuracy: 0.01, "the cap's 2 mm prism")
        vm.commitTool()
        let after = try XCTUnwrap(vm.session.document.bodies.first { $0.id == body.id }?.brep)
        let removed = before - OCCTKernel.volume(after)
        XCTAssertEqual(removed, before - OCCTKernel.volume(shown), accuracy: 1e-3)
        XCTAssertEqual(removed, 6.29 * 2, accuracy: 0.2, "only the prism: the round stays")
    }

    func testExtrudeSwitchDragBuildsTheCutBodyInTheBackground() throws {
        let (vm, body) = try editor()
        let before = OCCTKernel.volume(try XCTUnwrap(body.brep))
        try tapCap(vm, body)
        vm.setFaceExtrudes(true)
        let c = KernelOps.faceCentroidPoint(try endCap(of: body))
        XCTAssertTrue(vm.beginToolDrag(ray: Ray(
            origin: SIMD3(Float(c.x) - 40, Float(c.y), Float(c.z)), direction: SIMD3(1, 0, 0))))
        vm.setExtrudeDistance(-1)
        // The Boolean lands from the background job, not on this call.
        let landed = expectation(description: "the cut body lands")
        func poll() {
            if let shown = vm.toolContext?.preview?.brep, vm.toolContext?.previewReplacesSource == true,
               abs(before - OCCTKernel.volume(shown) - 6.29) < 0.2 {
                landed.fulfill()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: poll)
            }
        }
        poll()
        wait(for: [landed], timeout: 10)
        vm.setExtrudeDistance(-2)
        vm.endToolDrag()
        let shown = try XCTUnwrap(vm.toolContext?.preview?.brep)
        XCTAssertEqual(before - OCCTKernel.volume(shown), 6.29 * 2, accuracy: 0.2,
                       "letting go settles the value on the spot")
    }

    /// The slot's back wall under the boss (8 × 1.9 mm, z = 5, facing −z),
    /// with an R0.6 round along its bottom edge whose ends meet the slot's
    /// side rounds, so the round cannot be re-made on its own (2026-12-10).
    private func slotWall(of body: Body) throws -> PlanarFace {
        let mesh = body.render
        var seen = Set<Int>()
        for t in 0..<mesh.triangleCount where !seen.contains(t) {
            guard let face = FaceTopology.planarFace(in: mesh, seedTriangle: t) else {
                seen.insert(t)
                continue
            }
            seen.formUnion(face.triangles)
            let c = KernelOps.faceCentroidPoint(face)
            if face.normal.z < -0.99, abs(c.z - 5) < 0.01,
               abs(MeasureKit.faceArea(mesh, triangles: face.triangles) - 15.34) < 0.05 { return face }
        }
        throw XCTSkip("no slot wall at z = 5")
    }

    func testOffsetOfTheSlotWallTakesItsRoundAlong() throws {
        let body = try plate()
        let brep = try XCTUnwrap(body.brep)
        let wall = try slotWall(of: body)
        let before = OCCTKernel.volume(brep)
        let roundsBefore = OCCTKernel.faceTypeCounts(brep).cylindrical
        for d in [-2.4, -7.0, 2.0] {
            let moved = try OCCTKernel.checkedOffsetFacesResultWithAncestry(
                brep, at: [KernelOps.faceCentroidPoint(wall)], distance: d,
                tolerance: OCCTKernel.matchTolerance(for: brep),
                flat: wall, render: body.render).get().handle
            XCTAssertTrue(OCCTKernel.healthReport(for: moved).isValid)
            // The whole 8 × 2.5 mm end moves, round included — not only the
            // 8 × 1.9 mm flat (15.2 mm³ per mm, the round left behind).
            XCTAssertEqual(OCCTKernel.volume(moved) - before, 20 * d, accuracy: 0.05, "\(d) mm")
            XCTAssertEqual(OCCTKernel.faceTypeCounts(moved).cylindrical, roundsBefore, "the round is still there")
        }
    }
}
