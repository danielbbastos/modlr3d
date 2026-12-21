import XCTest
import simd
@testable import modlr3d

/// Step 3 of the tool-speed plan: a preview deep copy keeps the source's face
/// triangulations, so a kernel op re-meshes only the faces it created.
final class FaceMeshReuseTests: XCTestCase {
    private func fixture() throws -> BRepHandle {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        return BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
    }
    private func box() throws -> BRepHandle {
        try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10), placement: .identity))
    }
    private func mesh(_ h: BRepHandle, linear: Double = OCCTKernel.renderLinearDeflection,
                      angular: Double = OCCTKernel.renderAngularDeflection) -> OCCTRenderMesh {
        OCCTBridge.renderMesh(from: h.shape, angularDeflection: angular, linearDeflection: linear)
    }
    private func coarseMesh(_ h: BRepHandle) -> OCCTRenderMesh {
        mesh(h, linear: OCCTKernel.coarseLinearDeflection, angular: OCCTKernel.coarseAngularDeflection)
    }
    private func faceCount(_ m: OCCTRenderMesh) -> Int {
        let ids = m.faceIndices.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        return Set(ids).count
    }
    private func floats(_ d: Data) -> [Float] { d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
    private func uints(_ d: Data) -> [UInt32] { d.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) } }

    /// Weld positions within `weld` (searching the neighbouring grid cells, so
    /// two coincident points never split across a cell boundary), then every
    /// undirected edge must border exactly 2 triangles.
    private func assertWatertight(_ m: OCCTRenderMesh, weld: Float = 1e-5,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let p = floats(m.positions), idx = uints(m.indices)
        let cell: Float = 1e-3
        var grid: [SIMD3<Int>: [UInt32]] = [:]   // cell -> welded ids
        var welded: [SIMD3<Float>] = []
        var map = [UInt32](repeating: 0, count: p.count / 3)
        for i in 0..<(p.count / 3) {
            let v = SIMD3<Float>(p[3*i], p[3*i+1], p[3*i+2])
            let c = SIMD3<Int>(Int((v.x / cell).rounded(.down)), Int((v.y / cell).rounded(.down)),
                               Int((v.z / cell).rounded(.down)))
            var found: UInt32?
            search: for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                for id in grid[c &+ SIMD3(dx, dy, dz)] ?? [] where simd_distance(welded[Int(id)], v) <= weld {
                    found = id; break search
                }
            } } }
            if let found { map[i] = found; continue }
            let n = UInt32(welded.count)
            welded.append(v)
            grid[c, default: []].append(n)
            map[i] = n
        }
        var edges: [UInt64: Int] = [:]
        for t in stride(from: 0, to: idx.count, by: 3) {
            for (a, b) in [(0, 1), (1, 2), (2, 0)] {
                let u = map[Int(idx[t + a])], v = map[Int(idx[t + b])]
                if u == v { continue }
                edges[(UInt64(min(u, v)) << 32) | UInt64(max(u, v)), default: 0] += 1
            }
        }
        XCTAssertTrue(edges.values.allSatisfy { $0 == 2 }, "open or non-manifold seams", file: file, line: line)
    }

    private func meshVolume(_ m: OCCTRenderMesh) -> Double {
        let p = floats(m.positions), idx = uints(m.indices)
        var v = 0.0
        for t in stride(from: 0, to: idx.count, by: 3) {
            func pt(_ i: UInt32) -> SIMD3<Double> { SIMD3(Double(p[3*Int(i)]), Double(p[3*Int(i)+1]), Double(p[3*Int(i)+2])) }
            v += simd_dot(pt(idx[t]), simd_cross(pt(idx[t+1]), pt(idx[t+2]))) / 6
        }
        return abs(v)
    }

    private func assertMatchesFull(_ reused: OCCTRenderMesh, _ full: OCCTRenderMesh,
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        assertWatertight(reused, file: file, line: line)
        let a = meshVolume(reused), b = meshVolume(full)
        XCTAssertEqual(a, b, accuracy: max(1e-3 * b, 1e-6), file: file, line: line)
        let pa = floats(reused.positions), pb = floats(full.positions)
        for axis in 0..<3 {
            let ra = stride(from: axis, to: pa.count, by: 3).map { pa[$0] }
            let rb = stride(from: axis, to: pb.count, by: 3).map { pb[$0] }
            let minA = try XCTUnwrap(ra.min(), "empty mesh", file: file, line: line)
            let maxA = try XCTUnwrap(ra.max(), "empty mesh", file: file, line: line)
            let minB = try XCTUnwrap(rb.min(), "empty reference mesh", file: file, line: line)
            let maxB = try XCTUnwrap(rb.max(), "empty reference mesh", file: file, line: line)
            XCTAssertEqual(Double(minA), Double(minB), accuracy: 1e-3, file: file, line: line)
            XCTAssertEqual(Double(maxA), Double(maxB), accuracy: 1e-3, file: file, line: line)
        }
    }

    func testDeepCopyOfMeshedBodyTessellatesNothingAndMatches() throws {
        let block = try fixture()
        let original = mesh(block)
        let copy = try XCTUnwrap(OCCTKernel.deepCopy(block))
        let copied = mesh(copy)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, 0)
        XCTAssertEqual(original.triangleCount, copied.triangleCount)
        XCTAssertEqual(original.positions, copied.positions)
        XCTAssertEqual(original.indices, copied.indices)
    }

    func testFilletOfDeepCopyRemeshesOnlyNewFaces() throws {
        let b = try box()
        _ = mesh(b)
        let copy = try XCTUnwrap(OCCTKernel.deepCopy(b))
        var result: BRepHandle?
        var edge = 0
        for i in 1...12 {
            if let r = try? OCCTKernel.filletResult(copy, edgeIndices: [i], radius: 1).get() {
                result = r; edge = i; break
            }
        }
        let filleted = try XCTUnwrap(result, "no edge filleted")
        let reused = mesh(filleted)
        let tessellated = OCCTBridge.debugLastTessellatedFaceCount
        let total = faceCount(reused)
        // The fillet face, its 2 trimmed neighbours and the 2 end faces that
        // gain an edge are new; the other 2 box faces keep their mesh.
        XCTAssertEqual(total, 7)
        XCTAssertEqual(tessellated, 5)
        // Reference: same op on a never-meshed box, everything meshed.
        let fresh = try XCTUnwrap(try? OCCTKernel.filletResult(try box(), edgeIndices: [edge], radius: 1).get())
        try assertMatchesFull(reused, mesh(fresh))
    }

    func testOffsetFaceOfDeepCopyRemeshesOnlyChangedFaces() throws {
        let block = try fixture()
        _ = mesh(block)
        let copy = try XCTUnwrap(OCCTKernel.deepCopy(block))
        func run(_ h: BRepHandle) throws -> BRepHandle {
            try OCCTKernel.offsetFacesResult(
                h, at: [SIMD3(2.15, 0.4, 4.1)], distance: -0.2,
                tolerance: OCCTKernel.matchTolerance(for: h),
                includeTangent: true, capturingFailure: false).get()
        }
        let reused = mesh(try run(copy))
        let tessellated = OCCTBridge.debugLastTessellatedFaceCount
        let total = faceCount(reused)
        // Measured 2026-12-14: the moved wall and the 4 faces it trims.
        XCTAssertEqual(total, 16)
        XCTAssertEqual(tessellated, 5)
        try assertMatchesFull(reused, mesh(try run(try fixture())))
    }

    func testBooleanSubtractOfDeepCopyRemeshesOnlyNewFaces() throws {
        let b = try box()
        _ = mesh(b)
        let tool = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 2, height: 30), placement: .identity))
        let copy = try XCTUnwrap(OCCTKernel.deepCopy(b))
        let cut = try XCTUnwrap(OCCTKernel.boolean(copy, tool, op: OCCTKernel.booleanOp(.subtract)))
        let reused = mesh(cut)
        let tessellated = OCCTBridge.debugLastTessellatedFaceCount
        let total = faceCount(reused)
        // The bore and the 2 faces it pierces are new; 4 box faces keep their mesh.
        XCTAssertEqual(total, 7)
        XCTAssertEqual(tessellated, 3)
        let fresh = try XCTUnwrap(OCCTKernel.boolean(try box(), tool, op: OCCTKernel.booleanOp(.subtract)))
        try assertMatchesFull(reused, mesh(fresh))
    }

    func testDeepCopySharesNoTShapesWithOriginal() throws {
        let block = try fixture()
        let before = mesh(block)
        let copy = try XCTUnwrap(OCCTKernel.deepCopy(block))
        // A finer deflection rebuilds every face of the copy...
        let finer = mesh(copy, linear: OCCTKernel.renderLinearDeflection * 0.25)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, faceCount(before))
        XCTAssertGreaterThan(finer.triangleCount, before.triangleCount)
        // ...and leaves the original's triangulation alone. The packed cache is
        // cleared first, so this reads the original's triangulation itself.
        OCCTBridge.debugClearFaceMeshCache()
        let after = mesh(block)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, 0)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastHits, 0)
        XCTAssertEqual(before.positions, after.positions)
        XCTAssertEqual(before.indices, after.indices)
    }

    /// ShapeFix edits geometry in place, so a healed result must not keep the
    /// triangulations a preview copy shares with its source: the next
    /// tessellation re-meshes every face, and the source keeps its own mesh.
    func testHealedResultOfMeshedCopyIsRemeshedFromScratch() throws {
        let b = try box()
        let sourceMesh = mesh(b)
        let copy = try XCTUnwrap(OCCTKernel.deepCopy(b))
        let tool = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 2, height: 30), placement: .identity))
        let cut = try XCTUnwrap(OCCTKernel.boolean(copy, tool, op: OCCTKernel.booleanOp(.subtract)))
        let before = mesh(cut)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, 3)

        let healed = BRepHandle(try XCTUnwrap(OCCTBridge.debugHealedShape(cut.shape)))
        let after = mesh(healed)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, faceCount(after))
        try assertMatchesFull(after, before)

        OCCTBridge.debugClearFaceMeshCache()
        let sourceAgain = mesh(b)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, 0)
        XCTAssertEqual(sourceMesh.positions, sourceAgain.positions)
    }

    /// A preview copy is meshed off `PreviewKernelGate` while the source is
    /// read elsewhere. Re-meshing the copy from scratch at a finer deflection
    /// (new face triangulations and new edge polygons on the copy's own
    /// TEdges) on several threads, while other threads keep tessellating the
    /// source, must leave the source's triangulations and edge polygons as
    /// they were.
    func testConcurrentCopyRemeshLeavesSourceMeshUntouched() throws {
        let block = try fixture()
        let sourceMesh = mesh(block)
        let sourceEdges = try XCTUnwrap(OCCTKernel.kernelEdgeData(from: block))
        let copies = try (0..<4).map { _ in try XCTUnwrap(OCCTKernel.deepCopy(block)) }
        let finer = OCCTKernel.renderLinearDeflection * 0.25
        let lock = NSLock()
        var copyTriangles: [Int] = []
        var sourceReads: [OCCTRenderMesh] = []
        DispatchQueue.concurrentPerform(iterations: copies.count * 2) { i in
            if i % 2 == 0 {
                let m = self.mesh(copies[i / 2], linear: finer)
                lock.lock(); copyTriangles.append(m.triangleCount); lock.unlock()
            } else {
                let m = self.mesh(block)
                lock.lock(); sourceReads.append(m); lock.unlock()
            }
        }
        XCTAssertEqual(copyTriangles.count, copies.count)
        XCTAssertTrue(copyTriangles.allSatisfy { $0 > sourceMesh.triangleCount })
        for m in sourceReads {
            XCTAssertEqual(m.positions, sourceMesh.positions)
            XCTAssertEqual(m.indices, sourceMesh.indices)
        }

        // Read the source's own triangulation, not the packed cache.
        OCCTBridge.debugClearFaceMeshCache()
        let after = mesh(block)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, 0)
        XCTAssertEqual(after.positions, sourceMesh.positions)
        XCTAssertEqual(after.indices, sourceMesh.indices)
        let edgesAfter = try XCTUnwrap(OCCTKernel.kernelEdgeData(from: block))
        XCTAssertEqual(edgesAfter.segments, sourceEdges.segments)
        XCTAssertEqual(edgesAfter.ids, sourceEdges.ids)
    }

    /// The coarse preview deflection over a body meshed at render quality:
    /// unchanged faces keep their finer mesh, new faces are meshed coarse, and
    /// the seams between them must still close.
    func testCoarseMeshOverRenderQualityCopyStaysWatertight() throws {
        let block = try fixture()
        _ = mesh(block)
        let copy = try XCTUnwrap(OCCTKernel.deepCopy(block))
        let moved = try OCCTKernel.offsetFacesResult(
            copy, at: [SIMD3(2.15, 0.4, 4.1)], distance: -0.2,
            tolerance: OCCTKernel.matchTolerance(for: copy),
            includeTangent: true, capturingFailure: false).get()
        let mixed = coarseMesh(moved)
        let tessellated = OCCTBridge.debugLastTessellatedFaceCount
        XCTAssertLessThan(tessellated, faceCount(mixed))
        assertWatertight(mixed)

        let b = try box()
        _ = mesh(b)
        let tool = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 2, height: 30), placement: .identity))
        let cut = try XCTUnwrap(OCCTKernel.boolean(try XCTUnwrap(OCCTKernel.deepCopy(b)), tool,
                                                   op: OCCTKernel.booleanOp(.subtract)))
        assertWatertight(coarseMesh(cut))
    }

    func testDeepCopyHitsFaceMeshCacheAndMatchesFresh() throws {
        let block = try fixture()
        OCCTBridge.debugClearFaceMeshCache()
        let original = mesh(block)
        let total = faceCount(original)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastHits, 0)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastMisses, total)

        let copy = try XCTUnwrap(OCCTKernel.deepCopy(block))
        let copiedMesh = mesh(copy)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, 0)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastHits, total)
        XCTAssertEqual(OCCTBridge.debugFaceMeshCacheLastMisses, 0)
        XCTAssertEqual(copiedMesh.positions, original.positions)
        XCTAssertEqual(copiedMesh.normals, original.normals)
        XCTAssertEqual(copiedMesh.indices, original.indices)

        // An offset on the deep copy should re-pack only the changed faces and
        // hit the aliased cache entries for every untouched face.
        let moved = try OCCTKernel.offsetFacesResult(
            copy, at: [SIMD3(2.15, 0.4, 4.1)], distance: -0.2,
            tolerance: OCCTKernel.matchTolerance(for: copy),
            includeTangent: true, capturingFailure: false).get()
        let cachedOffset = mesh(moved)
        XCTAssertGreaterThan(OCCTBridge.debugFaceMeshCacheLastHits, 0)
        XCTAssertLessThan(OCCTBridge.debugFaceMeshCacheLastMisses, faceCount(cachedOffset))

        OCCTBridge.debugClearFaceMeshCache()
        let freshOffset = mesh(moved)
        XCTAssertEqual(cachedOffset.positions, freshOffset.positions)
        XCTAssertEqual(cachedOffset.normals, freshOffset.normals)
        XCTAssertEqual(cachedOffset.indices, freshOffset.indices)
    }
}
