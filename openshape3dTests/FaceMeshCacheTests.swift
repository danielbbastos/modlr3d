import XCTest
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
}
