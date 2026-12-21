import XCTest
import Euclid
import simd
@testable import modlr3d

private func makeBoxCutFilletGraph() throws -> (graph: FeatureGraph, boxID: BodyID) {
    let boxFeature = FeatureID()
    let cylFeature = FeatureID()
    let cutFeature = FeatureID()
    let filletFeature = FeatureID()
    let boxID = BodyID()
    let cylID = BodyID()
    var rev: UInt64 = 0
    func nextRev() -> UInt64 { rev += 1; return rev }

    let baseNodes = [
        FeatureNode(id: boxFeature, name: "Box",
                    kind: .primitive(spec: .box(width: 10, depth: 10, height: 10),
                                     placement: .identity),
                    outputBodyIDs: [boxID]),
        FeatureNode(id: cylFeature, name: "Drill",
                    kind: .primitive(spec: .cylinder(radius: 2, height: 30),
                                     placement: .identity),
                    outputBodyIDs: [cylID]),
        FeatureNode(id: cutFeature, name: "Cut",
                    kind: .boolean(kind: .subtract,
                                   target: BodyRef(producer: boxFeature, bodyID: boxID),
                                   tools: [BodyRef(producer: cylFeature, bodyID: cylID)]),
                    outputBodyIDs: []),
    ]
    let preFillet = FeatureGraph(nodes: baseNodes).evaluate(
        sketches: [], planes: [], naming: SignatureNaming(), nextRevision: nextRev)
    XCTAssertTrue(preFillet.errors.isEmpty, "box + cut failed: \(preFillet.errors)")
    let cutBody = try XCTUnwrap(preFillet.bodies.first { $0.id == boxID })
    let boxEdge = try XCTUnwrap(
        EdgeTopology.selectableEdges(from: cutBody.render)
            .first { $0.isConvex && $0.length > 9 },
        "cut box should have a full-length convex outer edge")
    let edgeRef = EdgeRef(
        body: BodyRef(producer: cutFeature, bodyID: boxID),
        signature: EdgeTopology.signature(of: boxEdge))

    let graph = FeatureGraph(nodes: baseNodes + [
        FeatureNode(id: filletFeature, name: "Fillet",
                    kind: .fillet(body: BodyRef(producer: cutFeature, bodyID: boxID),
                                  edges: [edgeRef], radius: Expr(value: 1.0)),
                    outputBodyIDs: []),
    ])
    return (graph, boxID)
}

/// The bridge's per-face packed-mesh cache (docs/KERNEL_SPEED_PLAN.md step 1).
final class FaceMeshCacheTests: XCTestCase {
    private func fixture() throws -> BRepHandle {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        return BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
    }

    private func mesh(_ h: BRepHandle, linear: Double = OCCTKernel.renderLinearDeflection,
                      angular: Double = OCCTKernel.renderAngularDeflection) -> OCCTRenderMesh {
        OCCTBridge.renderMesh(from: h.shape, angularDeflection: angular, linearDeflection: linear)
    }

    private func assertSame(_ a: OCCTRenderMesh, _ b: OCCTRenderMesh, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.positions, b.positions, file: file, line: line)
        XCTAssertEqual(a.normals, b.normals, file: file, line: line)
        XCTAssertEqual(a.indices, b.indices, file: file, line: line)
        XCTAssertEqual(a.faceIndices, b.faceIndices, file: file, line: line)
    }

    func testSecondTessellationIsAllHitsAndIdentical() throws {
        let block = try fixture()
        OCCTBridge.debugClearFaceMeshCache()
        let first = mesh(block)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastHits, 0)
        let faces = OCCTBridge.debugFaceMeshCacheLastMisses
        XCTAssertGreaterThan(faces, 0)
        let second = mesh(block)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastHits, faces)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastMisses, 0)
        assertSame(first, second)
        XCTAssertGreaterThan(first.triangleCount, 0)
    }

    func testOffsetStepRepacksOnlyChangedFaces() throws {
        let block = try fixture()
        OCCTBridge.debugClearFaceMeshCache()
        _ = mesh(block)
        let moved = try OCCTKernel.offsetFacesResult(
            block, at: [SIMD3(2.15, 0.4, 4.1)], distance: -0.2,
            tolerance: OCCTKernel.matchTolerance(for: block),
            includeTangent: true, capturingFailure: false).get()
        _ = mesh(moved)
        let hits = OCCTBridge.debugFaceMeshCacheLastHits
        let misses = OCCTBridge.debugFaceMeshCacheLastMisses
        print("FaceMeshCache offset step: \(hits) hits, \(misses) misses")
        // Measured 2026-12-04: 11 hits, 5 misses of 16 faces (31%): the moved
        // wall and the faces it trims are new; the plan's < 25% does not hold
        // here, the unchanged faces all come from the cache.
        XCTAssertEqual(hits + misses, 16)
        XCTAssertGreaterThanOrEqual(hits, 11)
        // The cached result equals a from-scratch packing.
        let cached = mesh(moved)
        OCCTBridge.debugClearFaceMeshCache()
        assertSame(cached, mesh(moved))
    }

    func testDeflectionChangeMisses() throws {
        let block = try fixture()
        OCCTBridge.debugClearFaceMeshCache()
        _ = mesh(block)
        _ = mesh(block, linear: OCCTKernel.renderLinearDeflection * 2)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastHits, 0)
        XCTAssertGreaterThan(OCCTBridge.debugFaceMeshCacheLastMisses, 0)
        // Another deflection is its own key: it does not evict the first.
        _ = mesh(block)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastMisses, 0)
    }

    func testConcurrentTessellationsAgree() throws {
        // Meshing from scratch is not safe to run concurrently (the app
        // serialises it with PreviewKernelGate), so the copies are meshed here
        // first. renderMesh still calls BRepMesh_IncrementalMesh on every
        // call, but on an already-meshed copy it finds every face triangulated
        // and does no work; each thread reads only its own copy's topology.
        // What runs concurrently is the shared cache: its lock, LRU and
        // inserts. This still relies on that no-op mesher pass being
        // thread-safe on disjoint shapes, which the app never needs.
        let reference = mesh(try fixture())
        let copies = try (0..<4).map { _ in try fixture() }
        for c in copies { _ = mesh(c) }
        OCCTBridge.debugClearFaceMeshCache()
        var results = [OCCTRenderMesh?](repeating: nil, count: copies.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: copies.count * 3) { i in
            let m = mesh(copies[i % copies.count])
            lock.lock(); results[i % copies.count] = m; lock.unlock()
        }
        for m in results { assertSame(reference, try XCTUnwrap(m)) }
    }

    func testMeshedShapeStillChecksValid() throws {
        let block = try fixture()
        _ = mesh(block)
        XCTAssertTrue(OCCTKernel.healthReport(for: block).isValid)
    }

    func testAdoptBRepAndFeatureReplayLeaveEuclidMirrorLazy() throws {
        let block = try fixture()

        var lazyBody = Body(name: "Block", euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(lazyBody.adoptBRep(block))
        XCTAssertNil(lazyBody.euclid, "adoptBRep leaves euclid nil by default")
        let lazyMesh = lazyBody.euclidMesh()
        XCTAssertFalse(lazyMesh.polygons.isEmpty)
        XCTAssertTrue(lazyMesh.isWatertight)

        var eagerBody = Body(name: "Block", euclidMesh: Euclid.Mesh([]), revision: 2)
        XCTAssertTrue(eagerBody.adoptBRep(block, buildingEuclid: true))
        XCTAssertNotNil(eagerBody.euclid, "buildingEuclid: true opts into eager Euclid construction")

        let (graph, boxID) = try makeBoxCutFilletGraph()
        var rev: UInt64 = 0
        func nextRev() -> UInt64 { rev += 1; return rev }
        let result = graph.evaluate(
            sketches: [], planes: [], naming: SignatureNaming(), nextRevision: nextRev)
        XCTAssertTrue(result.errors.isEmpty, "multi-feature replay failed: \(result.errors)")
        let finalBody = try XCTUnwrap(result.bodies.first { $0.id == boxID })
        XCTAssertNotNil(finalBody.brep)
        XCTAssertNil(finalBody.euclid, "OCCT FeatureGraph replay leaves euclid nil")
        let rebuilt = finalBody.euclidMesh()
        XCTAssertFalse(rebuilt.polygons.isEmpty)
        XCTAssertTrue(rebuilt.isWatertight)
    }

    func testCacheHitsAndByteParityAcrossLocalPrismAndBoolean() throws {
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        defer { OCCTBridge.debugSetOffsetLocalPrismEnabled(true) }

        let stored = try fixture()
        let block = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
        let tol = OCCTKernel.matchTolerance(for: block)
        let backWall = SIMD3(2.15, 1.1, 0.0)
        let top = try XCTUnwrap(OCCTKernel.bounds(block)).max.y
        _ = OCCTKernel.renderMesh(from: block)

        func verify(_ label: String, minHits: Int, prepare: (() throws -> Void)? = nil,
                    op: () throws -> BRepHandle) throws {
            OCCTBridge.debugClearFaceMeshCache()
            try prepare?()
            _ = mesh(block)
            let result = try op()
            let cached = mesh(result)
            let hits = OCCTBridge.debugFaceMeshCacheLastHits
            XCTAssertGreaterThanOrEqual(hits, minHits, "\(label): expected >= \(minHits) cache hits, got \(hits)")
            OCCTBridge.debugClearFaceMeshCache()
            let fresh = mesh(result)
            assertSame(cached, fresh)
        }

        try verify("localPrism_pull", minHits: 15) {
            try OCCTKernel.offsetFacesResult(
                block, at: [backWall], distance: 0.2, tolerance: tol,
                includeTangent: true, capturingFailure: false).get()
        }

        try verify("localPrism_push", minHits: 9) {
            try OCCTKernel.offsetFacesResult(
                block, at: [backWall], distance: -0.2, tolerance: tol,
                includeTangent: true, capturingFailure: false).get()
        }

        var prewarmedCyl: BRepHandle?
        try verify("boolean_union", minHits: 15, prepare: {
            let m: [Double] = [1, 0, 0, 1.15, 0, 1, 0, top, 0, 0, 1, 1.8]
            let data = m.withUnsafeBufferPointer { Data(buffer: $0) }
            let cyl = BRepHandle(try XCTUnwrap(
                OCCTBridge.primitiveShape(ofKind: 1, a: 0.25, b: 3.0, c: 0, transform: data)))
            _ = OCCTKernel.renderMesh(from: cyl)
            prewarmedCyl = cyl
        }) {
            let cyl = try XCTUnwrap(prewarmedCyl)
            return try OCCTKernel.booleanResultWithAncestry(block, [cyl], op: 0).get().outcome.handle
        }
    }
}

/// M3D_BENCH=1 (TEST_RUNNER_M3D_BENCH=1 for xcodebuild) prints timings.
final class KernelSpeedBenchmarks: XCTestCase {
    func testTessellationAndOffsetStep() throws {
        guard ProcessInfo.processInfo.environment["M3D_BENCH"] == "1" else {
            throw XCTSkip("set M3D_BENCH=1")
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let stored = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let block = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
        func ms(_ t0: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6 }
        var t = DispatchTime.now()
        let full = OCCTBridge.renderMesh(from: block.shape, angularDeflection: OCCTKernel.renderAngularDeflection,
                                         linearDeflection: OCCTKernel.renderLinearDeflection)
        print("BENCH full tessellation: \(ms(t)) ms, \(full.triangleCount) triangles")
        t = DispatchTime.now()
        let moved = try OCCTKernel.offsetFacesResult(
            block, at: [SIMD3(2.15, 0.4, 4.1)], distance: -0.2,
            tolerance: OCCTKernel.matchTolerance(for: block),
            includeTangent: true, capturingFailure: false).get()
        let kernel = ms(t)
        t = DispatchTime.now()
        let m = OCCTBridge.renderMesh(from: moved.shape, angularDeflection: OCCTKernel.renderAngularDeflection,
                                      linearDeflection: OCCTKernel.renderLinearDeflection)
        print("BENCH offset step: kernel \(kernel) ms, mesh \(ms(t)) ms, \(m.triangleCount) triangles")
    }

    private func loadOrBuildReferenceHoledBlock() throws -> BRepHandle {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        if let raw = try? Data(contentsOf: url),
           let stored = OCCTBridge.rawShape(fromSerialized: raw),
           let deserialized = OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(BRepHandle(stored)))) {
            return deserialized
        }
        // Physical iOS devices cannot read host `#filePath` fixtures; build an
        // equivalent 4.3 x 2.2 x 4.1 mm 4-hole solid programmatically.
        let boxTransform: [Double] = [1, 0, 0, 2.15, 0, 1, 0, 0, 0, 0, 1, 2.05]
        let boxData = boxTransform.withUnsafeBufferPointer { Data(buffer: $0) }
        let box = BRepHandle(try XCTUnwrap(
            OCCTBridge.primitiveShape(ofKind: 0, a: 4.3, b: 4.1, c: 2.2, transform: boxData)))
        let holeSpots: [(Double, Double)] = [(0.9, 1.1), (3.4, 1.1), (0.9, 3.0), (3.4, 3.0)]
        let holes: [BRepHandle] = try holeSpots.map { x, z in
            let m: [Double] = [1, 0, 0, x, 0, 1, 0, -0.5, 0, 0, 1, z]
            let data = m.withUnsafeBufferPointer { Data(buffer: $0) }
            return BRepHandle(try XCTUnwrap(
                OCCTBridge.primitiveShape(ofKind: 1, a: 0.25, b: 3.5, c: 0, transform: data)))
        }
        return try OCCTKernel.booleanResultWithAncestry(box, holes, op: 1).get().outcome.handle
    }

    /// Step 3 benchmark: four Ø0.5 × 3 cylinders standing on the block's top
    /// (y = 2.2) on solid material between its four holes, fused
    /// sequentially vs as one multi-tool boolean, with valid cache OFF vs ON.
    func testFourCylinderUnion() throws {
        guard ProcessInfo.processInfo.environment["M3D_BENCH"] == "1" else {
            throw XCTSkip("set M3D_BENCH=1")
        }
        let block = try loadOrBuildReferenceHoledBlock()
        let top = try XCTUnwrap(OCCTKernel.bounds(block)).max.y
        let r = 0.25, h = 3.0
        let spots: [(Double, Double)] = [(1.15, 1.8), (3.15, 1.8), (2.15, 0.8), (2.15, 2.8)]
        func makeCylinders() throws -> [BRepHandle] {
            try spots.map { x, z -> BRepHandle in
                let m: [Double] = [1, 0, 0, x, 0, 1, 0, top, 0, 0, 1, z]
                let data = m.withUnsafeBufferPointer { Data(buffer: $0) }
                return BRepHandle(try XCTUnwrap(OCCTBridge.primitiveShape(ofKind: 1, a: r, b: h, c: 0, transform: data)))
            }
        }
        func ms(_ t0: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6 }
        let v0 = OCCTKernel.volume(block)
        defer {
            OCCTBridge.debugResetBooleanRunParallelToAuto()
            OCCTBridge.debugSetBooleanUseOBB(false)  // the default
            OCCTBridge.debugSetBooleanValidCacheEnabled(true)
        }
        // Warm-up: the first boolean pays one-off setup.
        let warmupCyls = try makeCylinders()
        _ = try OCCTKernel.booleanResultWithAncestry(block, warmupCyls[0], op: 0).get()

        var volumes: [Double] = []
        for validCache in [false, true] {
            OCCTBridge.debugSetBooleanValidCacheEnabled(validCache)
            func phase(_ key: String) -> Double { OCCTBridge.debugBooleanPhaseTimings()[key]?.doubleValue ?? 0 }

            let seqCylinders = try makeCylinders()
            OCCTBridge.debugResetBooleanPhaseTimings()
            var t = DispatchTime.now()
            var acc = block
            for cylinder in seqCylinders {
                acc = try OCCTKernel.booleanResultWithAncestry(acc, cylinder, op: 0).get().outcome.handle
            }
            let seqMs = ms(t), seqValidate = phase("validateInputs"), seqBuild = phase("build")

            let multiCylinders = try makeCylinders()
            OCCTBridge.debugResetBooleanPhaseTimings()
            t = DispatchTime.now()
            let multi = try OCCTKernel.booleanResultWithAncestry(block, multiCylinders, op: 0).get().outcome.handle
            let multiMs = ms(t), multiValidate = phase("validateInputs"), multiBuild = phase("build")

            print(String(format: "BENCH validCache=%@: sequential %.2f ms (validateInputs %.2f, build %.2f); multi-tool %.2f ms (validateInputs %.2f, build %.2f)",
                         validCache ? "ON" : "OFF",
                         seqMs, seqValidate, seqBuild,
                         multiMs, multiValidate, multiBuild))
            volumes += [OCCTKernel.volume(acc), OCCTKernel.volume(multi)]
        }
        print("BENCH volumes: block \(v0), results \(volumes)")
        for v in volumes { XCTAssertEqual(v, volumes[0], accuracy: 0.01) }
        XCTAssertEqual(volumes[0] - v0, 4 * Double.pi * r * r * h, accuracy: 0.01)
    }

    /// Step 2 benchmark: four hole rims on the reference holed block —
    /// `distinctEdgeCount` vs raw segment count, and `nearestEdgeIndex` call
    /// count with kernel edge IDs vs the nil-ID fallback.
    func testReferenceBodyEdgeCountAndNearestEdgeCalls() throws {
        guard ProcessInfo.processInfo.environment["M3D_BENCH"] == "1" else {
            throw XCTSkip("set M3D_BENCH=1")
        }
        #if DEBUG
        OCCTBridge.debugResetNearestEdgeIndexCallCount()
        defer { OCCTBridge.debugResetNearestEdgeIndexCallCount() }
        #endif

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let stored = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let block = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
        var body = Body(name: "Block", euclidMesh: .cube(size: 1), revision: 1)
        XCTAssertTrue(body.adoptBRep(block))

        let edges = EdgeTopology.selectableEdges(from: body.render)
        let sharpCurved = edges.filter { edge in
            edge.isConvex && simd_dot(edge.normalA, edge.normalB) < 0.5
        }
        let byID = Dictionary(grouping: sharpCurved.filter { $0.kernelEdge != nil }, by: { $0.kernelEdge! })
            .filter { $0.value.count > 4 }
        // The 4 closed circular hole rims (every vertex has degree 2).
        let closedRims = byID.filter { _, segs in
            var degree = [SIMD3<Int64>: Int]()
            for seg in segs {
                degree[EdgeTopology.weldKey(seg.start), default: 0] += 1
                degree[EdgeTopology.weldKey(seg.end), default: 0] += 1
            }
            return degree.values.allSatisfy { $0 == 2 }
        }
        let fourRimIDs = Array(closedRims.keys).sorted()
        let fourRims = sharpCurved.filter { $0.kernelEdge.map(fourRimIDs.contains) ?? false }
        let distinctCount = EdgeTopology.distinctEdgeCount(fourRims)
        let uniqueIDs = Array(Set(fourRims.compactMap(\.kernelEdge))).sorted()
        let tol = OCCTKernel.matchTolerance(for: block)

        #if DEBUG
        OCCTBridge.debugResetNearestEdgeIndexCallCount()
        #endif
        _ = OCCTKernel.edgeGeometry(block, meshEdges: fourRims, tolerance: tol)
        switch OCCTKernel.filletResult(block, edgeIndices: uniqueIDs, radius: 0.05) {
        case .success: break
        case let .failure(err):
            XCTFail("filletResult failed for \(uniqueIDs): \(err.message)")
            throw err
        }
        #if DEBUG
        let callsWithIDs = OCCTBridge.debugNearestEdgeIndexCallCount
        #endif

        var fallbackMesh = body.render
        fallbackMesh.kernelEdgeIDs = nil
        let fallbackEdges = EdgeTopology.selectableEdges(from: fallbackMesh)
        let fallbackRims = fallbackEdges.filter { fb in
            fourRims.contains { simd_length($0.midpoint - fb.midpoint) < 1e-4 }
        }
        #if DEBUG
        OCCTBridge.debugResetNearestEdgeIndexCallCount()
        #endif
        _ = OCCTKernel.edgeGeometry(block, meshEdges: fallbackRims, tolerance: tol)
        #if DEBUG
        let callsWithoutIDs = OCCTBridge.debugNearestEdgeIndexCallCount
        print("BENCH Step 2 (4 hole rims): distinctEdgeCount=\(distinctCount), rawSegments=\(fourRims.count), nearestEdgeCalls(withIDs)=\(callsWithIDs), nearestEdgeCalls(fallback)=\(callsWithoutIDs)")
        #else
        print("BENCH Step 2 (4 hole rims): distinctEdgeCount=\(distinctCount), rawSegments=\(fourRims.count)")
        #endif
        XCTAssertEqual(distinctCount, 4)
        #if DEBUG
        XCTAssertEqual(callsWithIDs, 0)
        XCTAssertEqual(callsWithoutIDs, fallbackRims.count)
        #endif
    }

    /// Step 4 benchmark: back-wall push (-0.2) and pull (+0.2) on the reference
    /// holed block with `BRepFeat_MakePrism` fast path OFF vs ON.
    func testLocalPrismPushPullBenchmark() throws {
        guard ProcessInfo.processInfo.environment["M3D_BENCH"] == "1" else {
            throw XCTSkip("set M3D_BENCH=1")
        }
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        defer {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
        }
        #endif

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let stored = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let block = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
        let tol = OCCTKernel.matchTolerance(for: block)
        let backWall = SIMD3(2.15, 1.1, 0.0)
        func ms(_ t0: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6 }

        // Warm-up both localPrism=OFF and localPrism=ON before timing.
        for enabled in [false, true] {
            #if DEBUG
            OCCTBridge.debugSetOffsetLocalPrismEnabled(enabled)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
            #endif
            _ = try OCCTKernel.offsetFacesResult(
                block, at: [backWall], distance: -0.2, tolerance: tol,
                includeTangent: true, capturingFailure: false).get()
        }

        let iterations = 5
        for d in [-0.2, 0.2] {
            var offOpMs = 0.0, offMeshMs = 0.0, offVolume = 0.0
            var onOpMs = 0.0, onMeshMs = 0.0, onVolume = 0.0
            var offLastHits = 0, offLastMisses = 0, offPrismHits = 0
            var onLastHits = 0, onLastMisses = 0, onPrismHits = 0

            for iter in 0..<iterations {
                let order = (iter % 2 == 0) ? [false, true] : [true, false]
                for enabled in order {
                    #if DEBUG
                    OCCTBridge.debugSetOffsetLocalPrismEnabled(enabled)
                    OCCTBridge.debugResetOffsetLocalPrismHitCount()
                    OCCTBridge.debugClearFaceMeshCache()
                    _ = OCCTKernel.renderMesh(from: block)
                    #endif
                    let t0 = DispatchTime.now()
                    let moved = try OCCTKernel.offsetFacesResult(
                        block, at: [backWall], distance: d, tolerance: tol,
                        includeTangent: true, capturingFailure: false).get()
                    let opElapsed = ms(t0)
                    let t1 = DispatchTime.now()
                    _ = OCCTKernel.renderMesh(from: moved)
                    let meshElapsed = ms(t1)
                    let vol = OCCTKernel.volume(moved)
                    if enabled {
                        onOpMs += opElapsed
                        onMeshMs += meshElapsed
                        onVolume = vol
                        #if DEBUG
                        onLastHits = OCCTBridge.debugFaceMeshCacheLastHits
                        onLastMisses = OCCTBridge.debugFaceMeshCacheLastMisses
                        onPrismHits += OCCTBridge.debugOffsetLocalPrismHitCount
                        #endif
                    } else {
                        offOpMs += opElapsed
                        offMeshMs += meshElapsed
                        offVolume = vol
                        #if DEBUG
                        offLastHits = OCCTBridge.debugFaceMeshCacheLastHits
                        offLastMisses = OCCTBridge.debugFaceMeshCacheLastMisses
                        offPrismHits += OCCTBridge.debugOffsetLocalPrismHitCount
                        #endif
                    }
                }
            }

            #if DEBUG
            XCTAssertGreaterThan(onPrismHits, 0)
            print(String(format: "BENCH Step 4 (d=%.1f, localPrism=OFF, order=alternating): kernel %.2f ms, mesh %.2f ms, cache %ld hits/%ld misses, prismHits=%ld, vol=%.4f",
                         d, offOpMs / Double(iterations), offMeshMs / Double(iterations),
                         offLastHits, offLastMisses, offPrismHits, offVolume))
            print(String(format: "BENCH Step 4 (d=%.1f, localPrism=ON, order=alternating): kernel %.2f ms, mesh %.2f ms, cache %ld hits/%ld misses, prismHits=%ld, vol=%.4f",
                         d, onOpMs / Double(iterations), onMeshMs / Double(iterations),
                         onLastHits, onLastMisses, onPrismHits, onVolume))
            #else
            print(String(format: "BENCH Step 4 (d=%.1f, localPrism=OFF, order=alternating): kernel %.2f ms, mesh %.2f ms, vol=%.4f",
                         d, offOpMs / Double(iterations), offMeshMs / Double(iterations), offVolume))
            print(String(format: "BENCH Step 4 (d=%.1f, localPrism=ON, order=alternating): kernel %.2f ms, mesh %.2f ms, vol=%.4f",
                         d, onOpMs / Double(iterations), onMeshMs / Double(iterations), onVolume))
            #endif
            XCTAssertEqual(offVolume, onVolume, accuracy: 0.01)
        }
    }

    /// Step 5 benchmark: `adoptBRep` with `buildingEuclid: true` vs default
    /// `false` on the reference holed block, plus a multi-feature `FeatureGraph`
    /// replay (box + cylinder cut + fillet) leaving `body.euclid == nil`.
    func testLazyEuclidCommitAndReplayBenchmark() throws {
        guard ProcessInfo.processInfo.environment["M3D_BENCH"] == "1" else {
            throw XCTSkip("set M3D_BENCH=1")
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let stored = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let block = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
        func ms(_ t0: DispatchTime) -> Double { Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6 }

        let (graph, boxID) = try makeBoxCutFilletGraph()
        var rev: UInt64 = 0
        func nextRev() -> UInt64 { rev += 1; return rev }

        // Warm-up.
        var warmEager = Body(name: "Block", euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(warmEager.adoptBRep(block, buildingEuclid: true))
        var warmLazy = Body(name: "Block", euclidMesh: Euclid.Mesh([]), revision: 2)
        XCTAssertTrue(warmLazy.adoptBRep(block))
        _ = graph.evaluate(sketches: [], planes: [], naming: SignatureNaming(), nextRevision: nextRev)

        let iterations = 5
        var eagerTotalMs = 0.0
        var lazyTotalMs = 0.0
        for iter in 0..<iterations {
            let order = (iter % 2 == 0) ? [true, false] : [false, true]
            for eager in order {
                var body = Body(name: "Block", euclidMesh: Euclid.Mesh([]), revision: 1)
                let t0 = DispatchTime.now()
                let ok = body.adoptBRep(block, buildingEuclid: eager)
                let elapsed = ms(t0)
                XCTAssertTrue(ok)
                if eager {
                    XCTAssertNotNil(body.euclid)
                    eagerTotalMs += elapsed
                } else {
                    XCTAssertNil(body.euclid)
                    lazyTotalMs += elapsed
                }
            }
        }

        var replayTotalMs = 0.0
        var replayTriangles = 0
        for _ in 0..<iterations {
            let t0 = DispatchTime.now()
            let res = graph.evaluate(
                sketches: [], planes: [], naming: SignatureNaming(), nextRevision: nextRev)
            replayTotalMs += ms(t0)
            XCTAssertTrue(res.errors.isEmpty)
            let finalBody = try XCTUnwrap(res.bodies.first { $0.id == boxID })
            XCTAssertNil(finalBody.euclid)
            replayTriangles = finalBody.render.triangleCount
        }

        let eagerAvg = eagerTotalMs / Double(iterations)
        let lazyAvg = lazyTotalMs / Double(iterations)
        let replayAvg = replayTotalMs / Double(iterations)
        print(String(format: "BENCH Step 5 (adoptBRep holed-block, %d iters): buildingEuclid=true %.2f ms, default(false) %.2f ms, speedup=%.2fx",
                     iterations, eagerAvg, lazyAvg, eagerAvg / max(lazyAvg, 1e-6)))
        print(String(format: "BENCH Step 5 (FeatureGraph box+cut+fillet replay, %d iters): %.2f ms, triangles=%d, euclid=nil",
                     iterations, replayAvg, replayTriangles))
    }

    func testStep5KernelSpeedBenchmarks() throws {
        guard ProcessInfo.processInfo.environment["M3D_BENCH"] == "1" else {
            throw XCTSkip("set M3D_BENCH=1")
        }
        #if DEBUG
        defer {
            OCCTKernel.debugSetOffsetPreferLocalIntersection(true)
            OCCTKernel.debugSetSkipPreviewValidation(true)
            OCCTKernel.debugResetValidationCallCount()
        }
        func ms(_ t0: DispatchTime) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        }

        let holed = try loadOrBuildReferenceHoledBlock()
        let holedTol = OCCTKernel.matchTolerance(for: holed)
        let frontWall = SIMD3(2.15, 0.4, 4.1)

        // Warm-up
        _ = try OCCTKernel.offsetFacesResult(
            holed, at: [frontWall], distance: -0.2, tolerance: holedTol, capturingFailure: false).get()

        let iterations = 5
        var fullMs = 0.0, localMs = 0.0
        var fullVol = 0.0, localVol = 0.0
        for iter in 0..<iterations {
            let order = (iter % 2 == 0) ? [false, true] : [true, false]
            for preferLocal in order {
                OCCTKernel.debugSetOffsetPreferLocalIntersection(preferLocal)
                let t0 = DispatchTime.now()
                let moved = try OCCTKernel.offsetFacesResult(
                    holed, at: [frontWall], distance: -0.2, tolerance: holedTol,
                    capturingFailure: false).get()
                let elapsed = ms(t0)
                if preferLocal {
                    localMs += elapsed
                    localVol = OCCTKernel.volume(moved)
                } else {
                    fullMs += elapsed
                    fullVol = OCCTKernel.volume(moved)
                }
            }
        }
        XCTAssertEqual(localVol, fullVol, accuracy: 1e-4)
        print(String(format: "BENCH Step 5 offset preferLocal (d=-0.2, %d iters): full=%.2f ms, local=%.2f ms, speedup=%.2fx",
                     iterations, fullMs / Double(iterations), localMs / Double(iterations),
                     fullMs / max(localMs, 1e-6)))

        // Preview validation skip vs full validation on filletResult and offsetFacesResult.
        let block = try XCTUnwrap(OCCTKernel.primitiveShape(
            .box(width: 30, depth: 30, height: 12), placement: .identity))
        let blockTol = OCCTKernel.matchTolerance(for: block)
        let topFrontEdge = try XCTUnwrap(OCCTKernel.edgeMidpoints(block).values.max {
            ($0.y + $0.z) < ($1.y + $1.z)
        })
        let topFace = SIMD3(0.0, 12.0, 0.0)

        var filletFullMs = 0.0, filletSkipMs = 0.0
        var offsetFullMs = 0.0, offsetSkipMs = 0.0
        var fullValCalls = 0, skipValCalls = 0

        for iter in 0..<iterations {
            let order = (iter % 2 == 0) ? [false, true] : [true, false]
            for skip in order {
                OCCTKernel.debugResetValidationCallCount()
                let tFillet = DispatchTime.now()
                if skip {
                    _ = try OCCTKernel.withPreviewValidationSkipped {
                        try OCCTKernel.filletResult(block, at: [topFrontEdge], radius: 2, tolerance: blockTol).get()
                    }
                } else {
                    _ = try OCCTKernel.filletResult(block, at: [topFrontEdge], radius: 2, tolerance: blockTol).get()
                }
                let fMs = ms(tFillet)

                let tOffset = DispatchTime.now()
                if skip {
                    _ = try OCCTKernel.withPreviewValidationSkipped {
                        try OCCTKernel.offsetFacesResult(
                            block, at: [topFace], distance: 2, tolerance: blockTol).get()
                    }
                } else {
                    _ = try OCCTKernel.offsetFacesResult(
                        block, at: [topFace], distance: 2, tolerance: blockTol).get()
                }
                let oMs = ms(tOffset)

                let calls = OCCTKernel.debugValidationCallCount
                if skip {
                    filletSkipMs += fMs
                    offsetSkipMs += oMs
                    skipValCalls += calls
                } else {
                    filletFullMs += fMs
                    offsetFullMs += oMs
                    fullValCalls += calls
                }
            }
        }
        print(String(format: "BENCH Step 5 previewValidationSkip (%d iters): fillet full=%.2f ms vs skip=%.2f ms; offset full=%.2f ms vs skip=%.2f ms; valCalls full=%d vs skip=%d",
                     iterations,
                     filletFullMs / Double(iterations), filletSkipMs / Double(iterations),
                     offsetFullMs / Double(iterations), offsetSkipMs / Double(iterations),
                     fullValCalls, skipValCalls))

        // maxFilletRadius / maxChamferDistance on a filleted/chamfered block.
        let filletedBlock = try OCCTKernel.filletResult(
            block, at: [topFrontEdge], radius: 2, tolerance: blockTol).get()
        let filletedTol = OCCTKernel.matchTolerance(for: filletedBlock)
        let backEdge = try XCTUnwrap(OCCTKernel.edgeMidpoints(filletedBlock).values.min {
            ($0.z - $0.y) < ($1.z - $1.y)
        })
        let chamferedBlock = try OCCTKernel.chamferResult(
            block, at: [topFrontEdge], distance: 2, tolerance: blockTol).get()
        let chamferedTol = OCCTKernel.matchTolerance(for: chamferedBlock)
        let chamferBackEdge = try XCTUnwrap(OCCTKernel.edgeMidpoints(chamferedBlock).values.min {
            ($0.z - $0.y) < ($1.z - $1.y)
        })

        OCCTKernel.debugResetValidationCallCount()
        let tMaxFillet = DispatchTime.now()
        let maxF = OCCTKernel.maxFilletRadius(filletedBlock, at: [backEdge], tolerance: filletedTol)
        let maxFilletMs = ms(tMaxFillet)
        let filletCapValCalls = OCCTKernel.debugValidationCallCount

        OCCTKernel.debugResetValidationCallCount()
        let tMaxChamfer = DispatchTime.now()
        let maxC = OCCTKernel.maxChamferDistance(chamferedBlock, at: [chamferBackEdge], tolerance: chamferedTol)
        let maxChamferMs = ms(tMaxChamfer)
        let chamferCapValCalls = OCCTKernel.debugValidationCallCount

        print(String(format: "BENCH Step 5 maxBlendSize: maxFilletRadius=%.3f in %.2f ms (valCalls=%d); maxChamferDistance=%.3f in %.2f ms (valCalls=%d)",
                     maxF, maxFilletMs, filletCapValCalls, maxC, maxChamferMs, chamferCapValCalls))
        #else
        throw XCTSkip("Step 5 benchmark requires DEBUG switches")
        #endif
    }

    /// Step 6 audit (Phase 1): measure per-face triangulation survival and
    /// `M3DFaceMeshCache` hit/miss rates across offset, boolean, and fillet ops.
    func testMeshPreservationAudit() throws {
        guard ProcessInfo.processInfo.environment["M3D_BENCH"] == "1" else {
            throw XCTSkip("set M3D_BENCH=1")
        }
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        defer { OCCTBridge.debugSetOffsetLocalPrismEnabled(true) }

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let stored = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let block = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
        let tol = OCCTKernel.matchTolerance(for: block)
        let backWall = SIMD3(2.15, 1.1, 0.0)
        let top = try XCTUnwrap(OCCTKernel.bounds(block)).max.y
        func ms(_ t0: DispatchTime) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        }

        // Pick one straight convex outer edge of `block` for the fillet case.
        var body = Body(name: "Block", euclidMesh: .cube(size: 1), revision: 1)
        XCTAssertTrue(body.adoptBRep(block))
        let filletEdge = try XCTUnwrap(
            EdgeTopology.selectableEdges(from: body.render)
                .first { $0.isConvex && $0.kernelEdge != nil && $0.length > 1.0 })
        let edgeIdx = try XCTUnwrap(filletEdge.kernelEdge)

        // Warm up `block`'s triangulation and `M3DFaceMeshCache`.
        _ = OCCTKernel.renderMesh(from: block)

        func audit(_ label: String, prewarm: (() throws -> Void)? = nil, op: () throws -> BRepHandle) throws {
            OCCTBridge.debugClearFaceMeshCache()
            try prewarm?()
            _ = OCCTKernel.renderMesh(from: block)
            let result = try op()
            let totalFaces = OCCTBridge.debugTotalFaceCount(of: result.shape)
            let triBefore = OCCTBridge.debugTriangulatedFaceCount(of: result.shape)
            let t0 = DispatchTime.now()
            _ = OCCTKernel.renderMesh(from: result)
            let meshMs = ms(t0)
            let hits = OCCTBridge.debugFaceMeshCacheLastHits
            let misses = OCCTBridge.debugFaceMeshCacheLastMisses
            print(String(format: "BENCH Step 6 audit [%@]: triBefore=%ld/%ld, mesh=%.2f ms, cache=%ld hits/%ld misses",
                         label, triBefore, totalFaces, meshMs, hits, misses))

            try prewarm?()
            _ = OCCTKernel.renderMesh(from: block)
            let resultForBreakdown = try op()
            let breakdown = OCCTBridge.debugMeasureTessellationBreakdown(
                of: resultForBreakdown.shape,
                linearDeflection: OCCTKernel.renderLinearDeflection,
                angularDeflection: OCCTKernel.renderAngularDeflection)
            print("BENCH Step 6 breakdown [\(label)]: \(breakdown)")
        }

        try audit("localPrism_pull") {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            return try OCCTKernel.offsetFacesResult(
                block, at: [backWall], distance: 0.2, tolerance: tol,
                includeTangent: true, capturingFailure: false).get()
        }

        try audit("localPrism_push") {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            return try OCCTKernel.offsetFacesResult(
                block, at: [backWall], distance: -0.2, tolerance: tol,
                includeTangent: true, capturingFailure: false).get()
        }

        try audit("brepOffset_push") {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(false)
            return try OCCTKernel.offsetFacesResult(
                block, at: [backWall], distance: -0.2, tolerance: tol,
                includeTangent: true, capturingFailure: false).get()
        }

        var prewarmedCyl: BRepHandle?
        try audit("boolean_union", prewarm: {
            let m: [Double] = [1, 0, 0, 1.15, 0, 1, 0, top, 0, 0, 1, 1.8]
            let data = m.withUnsafeBufferPointer { Data(buffer: $0) }
            let cyl = BRepHandle(try XCTUnwrap(
                OCCTBridge.primitiveShape(ofKind: 1, a: 0.25, b: 3.0, c: 0, transform: data)))
            _ = OCCTKernel.renderMesh(from: cyl)
            prewarmedCyl = cyl
        }) {
            let cyl = try XCTUnwrap(prewarmedCyl)
            return try OCCTKernel.booleanResultWithAncestry(block, [cyl], op: 0).get().outcome.handle
        }

        try audit("fillet_r0_05") {
            try OCCTKernel.filletResult(block, edgeIndices: [edgeIdx], radius: 0.05).get()
        }
        #else
        throw XCTSkip("mesh preservation audit requires DEBUG")
        #endif
    }

    /// Step 8 benchmark: larger/tilted 6-cylinder union (> 20 faces) testing all
    /// 4 `(runParallel × useOBB)` combinations, both solo and under concurrent
    /// background tessellation/offset contention.
    func testLargeTiltedBooleanParallelAndOBBBenchmark() async throws {
        guard ProcessInfo.processInfo.environment["M3D_BENCH"] == "1" else {
            throw XCTSkip("set M3D_BENCH=1")
        }
        #if DEBUG
        let block = try loadOrBuildReferenceHoledBlock()
        let bounds = try XCTUnwrap(OCCTKernel.bounds(block))
        let top = bounds.max.y
        let frontPoint = SIMD3(
            (bounds.min.x + bounds.max.x) * 0.5,
            (bounds.min.y + bounds.max.y) * 0.5,
            bounds.max.z)
        let tol = OCCTKernel.matchTolerance(for: block)
        func ms(_ t0: DispatchTime) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e6
        }

        let smallSpots: [(Double, Double)] = [(1.15, 1.8), (3.15, 1.8), (2.15, 0.8), (2.15, 2.8)]
        func makeSmallCylinders() throws -> [BRepHandle] {
            try smallSpots.map { x, z in
                let m: [Double] = [1, 0, 0, x, 0, 1, 0, top, 0, 0, 1, z]
                let data = m.withUnsafeBufferPointer { Data(buffer: $0) }
                return BRepHandle(try XCTUnwrap(
                    OCCTBridge.primitiveShape(ofKind: 1, a: 0.25, b: 3.0, c: 0, transform: data)))
            }
        }

        let spots: [(x: Double, z: Double, axis: SIMD3<Double>, angleDeg: Double)] = [
            (0.9, 0.9, SIMD3(1, 0, 1), 35),
            (2.15, 0.9, SIMD3(-1, 0, 1), 35),
            (3.4, 0.9, SIMD3(1, 0, -1), 35),
            (0.9, 2.7, SIMD3(-1, 0, -1), 35),
            (2.15, 2.7, SIMD3(1, 0, 0.5), 35),
            (3.4, 2.7, SIMD3(-0.5, 0, 1), 35),
        ]
        func makeTiltedCylinders() throws -> [BRepHandle] {
            try spots.map { spot in
                let q = simd_quatd(angle: spot.angleDeg * .pi / 180.0, axis: simd_normalize(spot.axis))
                let r = simd_double3x3(q)
                let ty = top - 0.6
                let m: [Double] = [
                    r.columns.0.x, r.columns.1.x, r.columns.2.x, spot.x,
                    r.columns.0.y, r.columns.1.y, r.columns.2.y, ty,
                    r.columns.0.z, r.columns.1.z, r.columns.2.z, spot.z,
                ]
                let data = m.withUnsafeBufferPointer { Data(buffer: $0) }
                return BRepHandle(try XCTUnwrap(
                    OCCTBridge.primitiveShape(ofKind: 1, a: 0.2, b: 3.0, c: 0, transform: data)))
            }
        }

        defer {
            OCCTBridge.debugResetBooleanRunParallelToAuto()
            OCCTBridge.debugSetBooleanUseOBB(false)
            OCCTBridge.debugSetBooleanValidCacheEnabled(true)
        }

        // Warm-up.
        OCCTBridge.debugSetBooleanRunParallel(false)
        OCCTBridge.debugSetBooleanUseOBB(false)
        let warmTools = try makeTiltedCylinders()
        let warmResult = try OCCTKernel.booleanResultWithAncestry(block, warmTools, op: 0).get().outcome.handle
        let baselineVolume = OCCTKernel.volume(warmResult)
        let totalFaces = OCCTBridge.debugTotalFaceCount(of: warmResult.shape)
        XCTAssertGreaterThan(totalFaces, 20)

        for (parallel, obb) in [(false, false), (true, false), (false, true), (true, true)] {
            OCCTBridge.debugSetBooleanRunParallel(parallel)
            OCCTBridge.debugSetBooleanUseOBB(obb)

            let seqTools = try makeTiltedCylinders()
            let tSeq = DispatchTime.now()
            var acc = block
            for tool in seqTools {
                acc = try OCCTKernel.booleanResultWithAncestry(acc, tool, op: 0).get().outcome.handle
            }
            let seqMs = ms(tSeq)
            XCTAssertEqual(OCCTKernel.volume(acc), baselineVolume, accuracy: 0.01)

            let multiTools = try makeTiltedCylinders()
            let tMulti = DispatchTime.now()
            let multi = try OCCTKernel.booleanResultWithAncestry(block, multiTools, op: 0).get().outcome.handle
            let multiMs = ms(tMulti)
            XCTAssertEqual(OCCTKernel.volume(multi), baselineVolume, accuracy: 0.01)

            let smallSeqTools = try makeSmallCylinders()
            let tSmallSeq = DispatchTime.now()
            var smallAcc = block
            for tool in smallSeqTools {
                smallAcc = try OCCTKernel.booleanResultWithAncestry(smallAcc, tool, op: 0).get().outcome.handle
            }
            let smallSeqMs = ms(tSmallSeq)

            let smallMultiTools = try makeSmallCylinders()
            let tSmallMulti = DispatchTime.now()
            let smallMulti = try OCCTKernel.booleanResultWithAncestry(block, smallMultiTools, op: 0).get().outcome.handle
            let smallMultiMs = ms(tSmallMulti)
            XCTAssertEqual(OCCTKernel.volume(smallAcc), OCCTKernel.volume(smallMulti), accuracy: 0.01)

            // Measure multi-tool union under concurrent PreviewJobQueue-like load.
            let bgBlock = try loadOrBuildReferenceHoledBlock()
            let stopFlag = M3DAtomicFlag()
            let bgTask = Task.detached(priority: .userInitiated) {
                while !stopFlag.isSet {
                    _ = OCCTKernel.renderMesh(from: bgBlock)
                    _ = OCCTKernel.offsetFacesResult(
                        bgBlock, at: [frontPoint], distance: -0.1,
                        tolerance: tol, includeTangent: true, capturingFailure: false)
                }
            }
            let multiBg: BRepHandle
            let multiBgMs: Double
            do {
                let bgTools = try makeTiltedCylinders()
                let tBg = DispatchTime.now()
                multiBg = try OCCTKernel.booleanResultWithAncestry(block, bgTools, op: 0).get().outcome.handle
                multiBgMs = ms(tBg)
                stopFlag.set()
                _ = await bgTask.value
            } catch {
                stopFlag.set()
                _ = await bgTask.value
                throw error
            }
            XCTAssertEqual(OCCTKernel.volume(multiBg), baselineVolume, accuracy: 0.01)

            print(String(format: "BENCH Step 8 (parallel=%@, obb=%@): small4(seq=%.2f, multi=%.2f) | tilted6(seq=%.2f, multi=%.2f, multi+bgLoad=%.2f ms, faces=%ld, vol=%.4f)",
                         parallel ? "ON " : "OFF",
                         obb ? "ON " : "OFF",
                         smallSeqMs, smallMultiMs,
                         seqMs, multiMs, multiBgMs, totalFaces, OCCTKernel.volume(multi)))
        }
        #else
        throw XCTSkip("Step 8 boolean benchmark requires DEBUG switches")
        #endif
    }
}

private final class M3DAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isSet: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}
