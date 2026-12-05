import XCTest
import Euclid
import simd
@testable import openshape3d

/// The bridge's per-face packed-mesh cache (docs/KERNEL_SPEED_PLAN.md step 1).
final class FaceMeshCacheTests: XCTestCase {
    private func fixture() throws -> BRepHandle {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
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
}

/// OS3D_BENCH=1 (TEST_RUNNER_OS3D_BENCH=1 for xcodebuild) prints timings.
final class KernelSpeedBenchmarks: XCTestCase {
    func testTessellationAndOffsetStep() throws {
        guard ProcessInfo.processInfo.environment["OS3D_BENCH"] == "1" else {
            throw XCTSkip("set OS3D_BENCH=1")
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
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

    /// Step 3 benchmark: four Ø0.5 × 3 cylinders standing on the block's top
    /// (y = 2.2) on solid material between its four Ø0.8 holes, fused
    /// sequentially vs as one multi-tool boolean, with valid cache OFF vs ON.
    func testFourCylinderUnion() throws {
        guard ProcessInfo.processInfo.environment["OS3D_BENCH"] == "1" else {
            throw XCTSkip("set OS3D_BENCH=1")
        }
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let stored = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let block = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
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
            OCCTBridge.debugSetBooleanRunParallel(false)  // the default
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
        guard ProcessInfo.processInfo.environment["OS3D_BENCH"] == "1" else {
            throw XCTSkip("set OS3D_BENCH=1")
        }
        #if DEBUG
        OCCTBridge.debugResetNearestEdgeIndexCallCount()
        defer { OCCTBridge.debugResetNearestEdgeIndexCallCount() }
        #endif

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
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
        guard ProcessInfo.processInfo.environment["OS3D_BENCH"] == "1" else {
            throw XCTSkip("set OS3D_BENCH=1")
        }
        #if DEBUG
        OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
        OCCTBridge.debugResetOffsetLocalPrismHitCount()
        defer {
            OCCTBridge.debugSetOffsetLocalPrismEnabled(true)
            OCCTBridge.debugResetOffsetLocalPrismHitCount()
        }
        #endif

        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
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
}
