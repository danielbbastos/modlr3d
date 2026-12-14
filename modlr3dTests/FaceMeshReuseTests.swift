import XCTest
import simd
@testable import modlr3d

/// Step 3 of the tool-speed plan: a preview deep copy keeps the source's face
/// triangulations, so a kernel op re-meshes only the faces it created.
final class FaceMeshReuseTests: XCTestCase {
    private func fixture() throws -> BRepHandle {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        return BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
    }
    private func box() throws -> BRepHandle {
        try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10), placement: .identity))
    }
    private func mesh(_ h: BRepHandle, linear: Double = OCCTKernel.renderLinearDeflection) -> OCCTRenderMesh {
        OCCTBridge.renderMesh(from: h.shape, angularDeflection: OCCTKernel.renderAngularDeflection,
                              linearDeflection: linear)
    }
    private func faceCount(_ m: OCCTRenderMesh) -> Int {
        let ids = m.faceIndices.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) }
        return Set(ids).count
    }
    private func floats(_ d: Data) -> [Float] { d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
    private func uints(_ d: Data) -> [UInt32] { d.withUnsafeBytes { Array($0.bindMemory(to: UInt32.self)) } }

    /// Weld positions, then every undirected edge must border exactly 2 triangles.
    private func assertWatertight(_ m: OCCTRenderMesh, file: StaticString = #filePath, line: UInt = #line) {
        let p = floats(m.positions), idx = uints(m.indices)
        var ids: [SIMD3<Int>: UInt32] = [:]
        var map = [UInt32](repeating: 0, count: p.count / 3)
        for i in 0..<(p.count / 3) {
            let k = SIMD3<Int>(Int((p[3*i] * 1e4).rounded()), Int((p[3*i+1] * 1e4).rounded()),
                               Int((p[3*i+2] * 1e4).rounded()))
            if let e = ids[k] { map[i] = e } else { let n = UInt32(ids.count); ids[k] = n; map[i] = n }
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
                                   file: StaticString = #filePath, line: UInt = #line) {
        assertWatertight(reused, file: file, line: line)
        let a = meshVolume(reused), b = meshVolume(full)
        XCTAssertEqual(a, b, accuracy: max(1e-3 * b, 1e-6), file: file, line: line)
        let pa = floats(reused.positions), pb = floats(full.positions)
        for axis in 0..<3 {
            let ra = stride(from: axis, to: pa.count, by: 3).map { pa[$0] }
            let rb = stride(from: axis, to: pb.count, by: 3).map { pb[$0] }
            XCTAssertEqual(Double(ra.min()!), Double(rb.min()!), accuracy: 1e-3, file: file, line: line)
            XCTAssertEqual(Double(ra.max()!), Double(rb.max()!), accuracy: 1e-3, file: file, line: line)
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
        for i in 1...12 where result == nil {
            result = try? OCCTKernel.filletResult(copy, edgeIndices: [i], radius: 1).get(); edge = i
        }
        let filleted = try XCTUnwrap(result, "no edge filleted")
        let reused = mesh(filleted)
        let tessellated = OCCTBridge.debugLastTessellatedFaceCount
        let total = faceCount(reused)
        print("FaceMeshReuse fillet edge \(edge): \(tessellated) of \(total) faces tessellated")
        XCTAssertLessThan(tessellated, total)
        // Reference: same op on a never-meshed box, everything meshed.
        let fresh = try XCTUnwrap(try? OCCTKernel.filletResult(try box(), edgeIndices: [edge], radius: 1).get())
        assertMatchesFull(reused, mesh(fresh))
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
        print("FaceMeshReuse offset: \(tessellated) of \(total) faces tessellated")
        XCTAssertLessThan(tessellated, total)
        assertMatchesFull(reused, mesh(try run(try fixture())))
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
        print("FaceMeshReuse subtract: \(tessellated) of \(total) faces tessellated")
        XCTAssertLessThan(tessellated, total)
        let fresh = try XCTUnwrap(OCCTKernel.boolean(try box(), tool, op: OCCTKernel.booleanOp(.subtract)))
        assertMatchesFull(reused, mesh(fresh))
    }

    func testDeepCopySharesNoTShapesWithOriginal() throws {
        let block = try fixture()
        let before = mesh(block)
        let copy = try XCTUnwrap(OCCTKernel.deepCopy(block))
        _ = mesh(copy, linear: OCCTKernel.renderLinearDeflection * 0.25)
        let after = mesh(block)
        XCTAssertEqual(OCCTBridge.debugLastTessellatedFaceCount, 0)
        XCTAssertEqual(before.positions, after.positions)
        XCTAssertEqual(before.indices, after.indices)
    }
}
