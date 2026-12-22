//
//  DragCacheTests.swift
//  modlr3dTests
//
//  Step 4 of TOOL_SPEED_PLAN: shape-level lazy caches and per-drag prepared
//  plans avoid rebuilding topology maps, target resolution, and defeaturing on
//  every drag preview frame. Pure values — no DocumentSession.
//

import XCTest
import simd
import Euclid
@testable import modlr3d

#if DEBUG
final class DragCacheTests: XCTestCase {

    override func setUp() {
        super.setUp()
        resetDebugState()
    }

    override func tearDown() {
        resetDebugState()
        super.tearDown()
    }

    private func resetDebugState() {
        EditorViewModel.BlendPreviewDebug.reset()
        EditorViewModel.ShellPreviewDebug.reset()
        EditorViewModel.FacePreviewDebug.reset()
        OCCTKernel.debugResetDragCacheStats()
        OCCTKernel.debugResetValidationCallCount()
        OCCTKernel.debugSetSkipPreviewValidation(true)
        OCCTKernel.forgetPushPullCache()
    }

    private func boxBody(size: Double = 20, transform: Transform3D = .identity) throws -> Body {
        let half = size * 0.5
        let loop: [SIMD2<Double>] = [
            SIMD2(-half, -half),
            SIMD2(half, -half),
            SIMD2(half, half),
            SIMD2(-half, half),
        ]
        let handle = try XCTUnwrap(OCCTKernel.extrudeShape(
            outerLoop: loop, holes: [], zMin: 0, zMax: size,
            origin: .zero, xAxis: SIMD3(1, 0, 0),
            yAxis: SIMD3(0, 1, 0), normal: SIMD3(0, 0, 1)))
        var body = Body(id: BodyID(), name: "Box", transform: transform,
                        primitive: nil, euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body.adoptBRep(handle, buildingEuclid: false))
        return body
    }

    private func assertSameGeometry(_ a: BRepHandle, _ b: BRepHandle, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(OCCTKernel.volume(a), OCCTKernel.volume(b), accuracy: 1e-4, file: file, line: line)
        let ba = try XCTUnwrap(OCCTKernel.bounds(a), file: file, line: line)
        let bb = try XCTUnwrap(OCCTKernel.bounds(b), file: file, line: line)
        XCTAssertEqual(ba.min.x, bb.min.x, accuracy: 1e-4, file: file, line: line)
        XCTAssertEqual(ba.min.y, bb.min.y, accuracy: 1e-4, file: file, line: line)
        XCTAssertEqual(ba.min.z, bb.min.z, accuracy: 1e-4, file: file, line: line)
        XCTAssertEqual(ba.max.x, bb.max.x, accuracy: 1e-4, file: file, line: line)
        XCTAssertEqual(ba.max.y, bb.max.y, accuracy: 1e-4, file: file, line: line)
        XCTAssertEqual(ba.max.z, bb.max.z, accuracy: 1e-4, file: file, line: line)
    }

    // MARK: 1. Shape-level cache

    func testShapeLevelCacheBuildsBoundsVolumeAndAdjacencyOnce() throws {
        let body = try boxBody()
        let brep = try XCTUnwrap(body.brep)

        OCCTKernel.debugResetDragCacheStats()
        let b1 = try XCTUnwrap(OCCTKernel.bounds(brep))
        let b2 = try XCTUnwrap(OCCTKernel.bounds(brep))
        XCTAssertEqual(b1.min, b2.min)
        XCTAssertEqual(b1.max, b2.max)

        let v1 = OCCTKernel.volume(brep)
        let v2 = OCCTKernel.volume(brep)
        XCTAssertEqual(v1, v2, accuracy: 1e-9)

        let adj1 = OCCTKernel.edgeFaceAdjacency(brep)
        let adj2 = OCCTKernel.edgeFaceAdjacency(brep)
        XCTAssertEqual(adj1.count, adj2.count)
        XCTAssertEqual(adj1.count, 12)

        let stats = OCCTKernel.debugDragCacheStats
        XCTAssertEqual(stats.boundsBuilds, 1)
        XCTAssertEqual(stats.volumeBuilds, 1)
        XCTAssertEqual(stats.edgeFacesBuilds, 1)
    }

    // MARK: 2. Blend plan cache

    func testBlendPlanCacheReusesCopyAndPlanAcrossSizesAndInvalidatesOnChange() throws {
        let source = try boxBody()
        let brep = try XCTUnwrap(source.brep)
        let adj = OCCTKernel.edgeFaceAdjacency(brep)
        let edge1 = try XCTUnwrap(adj.first?.edge)
        let edge2 = try XCTUnwrap(adj.dropFirst().first?.edge)
        let midpoints = OCCTKernel.edgeMidpoints(brep)
        let p1 = try XCTUnwrap(midpoints[edge1])

        // Fillet by edgeIndices across 3 drag values.
        let cache = EditorViewModel.FacePreviewSourceCopy()
        let ticket = PreviewKernelGate.ticket()
        EditorViewModel.BlendPreviewDebug.reset()
        OCCTKernel.debugResetDragCacheStats()

        for r in [0.8, 1.5, 2.2] {
            let inputs = EditorViewModel.BlendPreviewInputs(
                kind: .fillet, isFillet: true, value: r, source: source,
                midpoints: [p1], edgeIndices: [edge1], specs: [],
                meshRefusal: "mesh", skipValidation: true)
            let built = EditorViewModel.buildBlend(inputs, revision: 0, ticket: ticket, sourceCopy: cache)
            let previewBrep = try XCTUnwrap(built.body?.brep, built.failure ?? "missing fillet body")
            let expected = try OCCTKernel.filletResult(brep, edgeIndices: [edge1], radius: r).get()
            try assertSameGeometry(previewBrep, expected)
        }

        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.previewCopies, 1)
        XCTAssertEqual(OCCTKernel.debugDragCacheStats.dragPlanBuilds, 1)
        XCTAssertEqual(OCCTKernel.debugDragCacheStats.edgeFacesBuilds, 1)

        // Changing selection rebuilds the plan without recopying the body.
        let chamferInputs = EditorViewModel.BlendPreviewInputs(
            kind: .chamfer, isFillet: false, value: 1.0, source: source,
            midpoints: [p1], edgeIndices: [edge2], specs: [],
            meshRefusal: "mesh", skipValidation: true)
        let chamferBuilt = EditorViewModel.buildBlend(
            chamferInputs, revision: 0, ticket: ticket, sourceCopy: cache)
        let chamferBrep = try XCTUnwrap(chamferBuilt.body?.brep)
        let expectedChamfer = try OCCTKernel.chamferResult(brep, edgeIndices: [edge2], distance: 1.0).get()
        try assertSameGeometry(chamferBrep, expectedChamfer)
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.previewCopies, 1)
        XCTAssertEqual(OCCTKernel.debugDragCacheStats.dragPlanBuilds, 2)

        // Changing source BRepHandle invalidates both copy and plan.
        let source2 = try boxBody(size: 24)
        let brep2 = try XCTUnwrap(source2.brep)
        let edgeOn2 = try XCTUnwrap(OCCTKernel.edgeFaceAdjacency(brep2).first?.edge)
        let pOn2 = try XCTUnwrap(OCCTKernel.edgeMidpoints(brep2)[edgeOn2])
        let inputs2 = EditorViewModel.BlendPreviewInputs(
            kind: .fillet, isFillet: true, value: 1.0, source: source2,
            midpoints: [pOn2], edgeIndices: [edgeOn2], specs: [],
            meshRefusal: "mesh", skipValidation: true)
        let built2 = EditorViewModel.buildBlend(inputs2, revision: 0, ticket: ticket, sourceCopy: cache)
        XCTAssertNotNil(built2.body?.brep)
        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.previewCopies, 2)
        XCTAssertEqual(OCCTKernel.debugDragCacheStats.dragPlanBuilds, 3)
    }

    // MARK: 3. Shell plan cache

    func testShellPlanCacheReusesCopyAndPlanAcrossThicknesses() throws {
        let source = try boxBody()
        let brep = try XCTUnwrap(source.brep)
        let openPoint = SIMD3<Double>(0, 0, 20)
        let tolerance = OCCTKernel.matchTolerance(for: brep)

        let cache = EditorViewModel.FacePreviewSourceCopy()
        let ticket = PreviewKernelGate.ticket()
        EditorViewModel.ShellPreviewDebug.reset()
        OCCTKernel.debugResetDragCacheStats()

        for thickness in [1.0, 1.8, 2.5] {
            let inputs = EditorViewModel.ShellPreviewInputs(
                source: source, thickness: thickness, corner: .round,
                openPoints: [openPoint], openFaces: [])
            let built = EditorViewModel.buildShell(
                inputs, revision: 0, ticket: ticket, sourceCopy: cache)
            let previewBrep = try XCTUnwrap(built.body?.brep, built.failure ?? "missing shell body")
            let expected = try OCCTKernel.shellResult(
                brep, openingAt: [openPoint], thickness: thickness, tolerance: tolerance).get()
            try assertSameGeometry(previewBrep, expected)
        }

        XCTAssertEqual(EditorViewModel.ShellPreviewDebug.previewCopies, 1)
        XCTAssertEqual(OCCTKernel.debugDragCacheStats.dragPlanBuilds, 1)
    }

    // MARK: 4. Offset Face plan cache

    func testOffsetFacePlanCacheReusesPlanAndSkipsValidationDuringLiveDrag() throws {
        let source = try boxBody()
        let brep = try XCTUnwrap(source.brep)
        let topPoint = SIMD3<Double>(0, 0, 20)
        let tolerance = OCCTKernel.matchTolerance(for: brep)
        let id = BodyID()

        let cache = EditorViewModel.FacePreviewSourceCopy()
        let ticket = PreviewKernelGate.ticket()
        EditorViewModel.FacePreviewDebug.reset()
        OCCTKernel.debugResetDragCacheStats()
        OCCTKernel.debugResetValidationCallCount()

        var cachedBreps: [(Double, BRepHandle)] = []
        for d in [2.0, 5.0, -3.0] {
            let inputs = EditorViewModel.FacePreviewInputs(
                source: source, distance: d, isOffsetFace: true,
                op: .offset(points: [topPoint], local: d, flat: nil),
                skipValidation: true)
            let preview = try EditorViewModel.buildFacePreview(
                inputs, id: id, revision: 0, forCommit: false,
                ticket: ticket, sourceCopy: cache).get()
            cachedBreps.append((d, try XCTUnwrap(preview.brep)))
        }

        XCTAssertEqual(EditorViewModel.FacePreviewDebug.previewCopies, 1)
        XCTAssertEqual(OCCTKernel.debugDragCacheStats.dragPlanBuilds, 1)
        XCTAssertEqual(OCCTKernel.debugValidationCallCount, 0,
                       "live Offset Face drag with skipValidation should not force BRepCheck_Analyzer via history")

        for (d, previewBrep) in cachedBreps {
            let expected = try OCCTKernel.checkedOffsetFacesResultWithAncestry(
                brep, at: [topPoint], distance: d, tolerance: tolerance,
                flat: nil, render: source.render).get().handle
            try assertSameGeometry(previewBrep, expected)
        }
    }

    // MARK: 5. Reblend plan cache

    func testReblendPlanCacheDefeaturesOnceAcrossRadii() throws {
        let rawBox = try boxBody()
        let rawBrep = try XCTUnwrap(rawBox.brep)
        let tol = OCCTKernel.matchTolerance(for: rawBrep)
        let edgePoint = SIMD3<Double>(10, 0, 20)
        let filletedBrep = try OCCTKernel.filletResult(
            rawBrep, at: [edgePoint], radius: 2.0, tolerance: tol).get()
        var filletedBody = Body(id: BodyID(), name: "Filleted", transform: .identity,
                                primitive: nil, euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(filletedBody.adoptBRep(filletedBrep, buildingEuclid: false))

        // Midpoint of a cylinder face along the (x=10, z=20) edge after R2 fillet:
        // cylinder center is at (8, 0, 18), point at 45 deg is (8 + sqrt(2), 0, 18 + sqrt(2)).
        let roundPoint = SIMD3<Double>(8 + sqrt(2), 0, 18 + sqrt(2))
        let id = BodyID()

        let cache = EditorViewModel.FacePreviewSourceCopy()
        let ticket = PreviewKernelGate.ticket()
        EditorViewModel.FacePreviewDebug.reset()
        OCCTKernel.debugResetDragCacheStats()
        OCCTKernel.debugResetValidationCallCount()

        var cachedBreps: [(Double, BRepHandle)] = []
        for radius in [1.0, 2.5, 3.5] {
            let inputs = EditorViewModel.FacePreviewInputs(
                source: filletedBody, distance: radius, isOffsetFace: true,
                op: .reblend(points: [roundPoint], radius: radius),
                skipValidation: true)
            let preview = try EditorViewModel.buildFacePreview(
                inputs, id: id, revision: 0, forCommit: false,
                ticket: ticket, sourceCopy: cache).get()
            cachedBreps.append((radius, try XCTUnwrap(preview.brep)))
        }

        XCTAssertEqual(EditorViewModel.FacePreviewDebug.previewCopies, 1)
        XCTAssertEqual(OCCTKernel.debugDragCacheStats.dragPlanBuilds, 1)
        XCTAssertEqual(OCCTKernel.debugValidationCallCount, 0)

        for (radius, previewBrep) in cachedBreps {
            let expected = try OCCTKernel.reblendResult(
                filletedBrep, at: [roundPoint], radius: radius,
                tolerance: OCCTKernel.matchTolerance(for: filletedBrep)).get()
            try assertSameGeometry(previewBrep, expected)
        }
    }

    // MARK: 6. Prism placed-body cache

    func testPrismPlacedBodyCacheMatchesUncachedOnTranslatedBody() throws {
        var transform = Transform3D.identity
        transform.translation = SIMD3(10, 5, 0)
        let source = try boxBody(size: 20, transform: transform)
        let plane = SketchPlane(
            origin: SIMD3(10, 5, 20),
            xAxis: SIMD3(1, 0, 0),
            yAxis: SIMD3(0, 1, 0)
        )
        let outer: [SIMD2<Double>] = [
            SIMD2(-4, -4), SIMD2(4, -4), SIMD2(4, 4), SIMD2(-4, 4),
        ]
        let unionOp = OCCTKernel.booleanOp(.union)
        let id = BodyID()
        let cache = EditorViewModel.FacePreviewSourceCopy()
        let ticket = PreviewKernelGate.ticket()
        EditorViewModel.FacePreviewDebug.reset()

        for zMax in [3.0, 6.5] {
            let inputs = EditorViewModel.FacePreviewInputs(
                source: source, distance: zMax, isOffsetFace: false,
                op: .prism(outer: outer, conic: nil, segments: [], holes: [],
                           plane: plane, zMin: 0, zMax: zMax, booleanOp: unionOp),
                isPrism: true, skipValidation: true)
            let cachedPreview = try EditorViewModel.buildFacePreview(
                inputs, id: id, revision: 0, forCommit: false,
                ticket: ticket, sourceCopy: cache).get()
            let uncachedPreview = try EditorViewModel.buildFacePreview(
                inputs, id: id, revision: 0, forCommit: false).get()
            try assertSameGeometry(
                try XCTUnwrap(cachedPreview.brep),
                try XCTUnwrap(uncachedPreview.brep))
        }

        XCTAssertEqual(EditorViewModel.FacePreviewDebug.previewCopies, 1)
    }

    // MARK: 7. World-point BlendPlan, failure non-caching, and byWedges non-destructiveness

    func testWorldPointBlendPlanReusesCopyAndPlanAcrossRadii() throws {
        let source = try boxBody()
        let brep = try XCTUnwrap(source.brep)
        let tol = OCCTKernel.matchTolerance(for: brep)
        let edgePoint = SIMD3<Double>(10, 0, 20)

        let cache = EditorViewModel.FacePreviewSourceCopy()
        let ticket = PreviewKernelGate.ticket()
        EditorViewModel.BlendPreviewDebug.reset()
        OCCTKernel.debugResetDragCacheStats()

        var cachedBreps: [(Double, BRepHandle)] = []
        for r in [0.8, 1.5, 2.2] {
            let inputs = EditorViewModel.BlendPreviewInputs(
                kind: .fillet, isFillet: true, value: r, source: source,
                midpoints: [edgePoint], edgeIndices: nil, specs: [],
                meshRefusal: "mesh", skipValidation: true)
            let built = EditorViewModel.buildBlend(inputs, revision: 0, ticket: ticket, sourceCopy: cache)
            cachedBreps.append((r, try XCTUnwrap(built.body?.brep, built.failure ?? "missing fillet body")))
        }

        XCTAssertEqual(EditorViewModel.BlendPreviewDebug.previewCopies, 1)
        XCTAssertEqual(OCCTKernel.debugDragCacheStats.dragPlanBuilds, 1)

        for (r, previewBrep) in cachedBreps {
            let expected = try OCCTKernel.filletResult(brep, at: [edgePoint], radius: r, tolerance: tol).get()
            try assertSameGeometry(previewBrep, expected)
        }
    }

    func testFailedPlanPreparationIsNotCachedAndNonFiniteShellThicknessRefused() throws {
        let source = try boxBody()
        let brep = try XCTUnwrap(source.brep)
        let tol = OCCTKernel.matchTolerance(for: brep)
        let cache = EditorViewModel.FacePreviewSourceCopy()
        let ticket = PreviewKernelGate.ticket()

        // A miss point fails without poisoning subsequent valid requests on the same cache.
        let missInputs = EditorViewModel.BlendPreviewInputs(
            kind: .fillet, isFillet: true, value: 1.0, source: source,
            midpoints: [SIMD3(500, 500, 500)], edgeIndices: nil, specs: [],
            meshRefusal: "mesh", skipValidation: true)
        let missBuilt = EditorViewModel.buildBlend(missInputs, revision: 0, ticket: ticket, sourceCopy: cache)
        XCTAssertNil(missBuilt.body)
        XCTAssertNotNil(missBuilt.failure)

        let validInputs = EditorViewModel.BlendPreviewInputs(
            kind: .fillet, isFillet: true, value: 1.2, source: source,
            midpoints: [SIMD3(10, 0, 20)], edgeIndices: nil, specs: [],
            meshRefusal: "mesh", skipValidation: true)
        let validBuilt = EditorViewModel.buildBlend(validInputs, revision: 0, ticket: ticket, sourceCopy: cache)
        XCTAssertNotNil(validBuilt.body?.brep)

        let shellPlan = try OCCTKernel.prepareShellPlan(brep, openingAt: [SIMD3(0, 0, 20)], tolerance: tol).get()
        for badThickness in [0.0, Double.nan, Double.infinity, -Double.infinity] {
            XCTAssertThrowsError(try OCCTKernel.shellResult(with: shellPlan, thickness: badThickness).get())
        }
    }

    func testReblendPlanThroughWedgesFallbackLeavesPlanSharpIntact() throws {
        let box = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 40, depth: 100, height: 20), placement: .identity))
        let b = try XCTUnwrap(OCCTKernel.bounds(box))
        let topEdge = SIMD3((b.min.x + b.max.x) / 2, b.max.y, b.max.z)
        let chamfered = try OCCTKernel.chamferResult(
            box, at: [topEdge], distance: 6, tolerance: OCCTKernel.matchTolerance(for: box)).get()
        let shape = try OCCTKernel.filletResult(
            chamfered, at: [SIMD3(topEdge.x, b.max.y - 6, b.max.z)], radius: 2,
            tolerance: OCCTKernel.matchTolerance(for: chamfered)).get()
        let tol = OCCTKernel.matchTolerance(for: shape)
        let root2 = 2.0.squareRoot()
        let t = 2 * tan(Double.pi / 8)
        let onRound = SIMD3(topEdge.x, b.max.y - 6 - t, b.max.z - 2)
            + simd_normalize(SIMD3(0.0, 1 / root2, 1 + 1 / root2)) * 2

        let plan = try OCCTKernel.prepareReblendPlan(shape, at: [onRound], tolerance: tol).get()
        // R5 builds via MakeFillet, R30 drops into byWedges() (cut/fuse on plan->_sharp),
        // then R5 runs again on the same cached plan to confirm _sharp was untouched.
        for r in [5.0, 30.0, 5.0] {
            let reblended = try OCCTKernel.reblendResult(with: plan, source: shape, radius: r).get()
            let expected = try OCCTKernel.reblendResult(shape, at: [onRound], radius: r, tolerance: tol).get()
            try assertSameGeometry(reblended, expected)
        }
    }
}
#endif
