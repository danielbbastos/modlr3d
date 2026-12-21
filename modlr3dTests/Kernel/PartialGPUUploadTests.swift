import XCTest
import Metal
import Euclid
import simd
@testable import modlr3d

#if DEBUG
final class PartialGPUUploadTests: XCTestCase {
    private func holedBlock() throws -> BRepHandle {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        return BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
    }

    private func makeDrawable(body: Body) -> BodyDrawable {
        BodyDrawable(
            id: body.id,
            renderMesh: body.render,
            edges: body.edges,
            meshRevision: body.meshRevision,
            modelMatrix: matrix_identity_float4x4,
            baseColor: SIMD4(0.7, 0.7, 0.7, 1)
        )
    }

    private func assertGPUVerticesMatchMesh(
        _ resources: BodyGPUResources,
        mesh: RenderMesh,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let gpuIndices = resources.indexBuffer.contents()
            .bindMemory(to: UInt32.self, capacity: resources.indexCount)
        let gpuPos = resources.positionBuffer.contents()
            .bindMemory(to: SIMD3<Float>.self, capacity: resources.positionBuffer.length / MemoryLayout<SIMD3<Float>>.stride)
        let gpuNorm = resources.normalBuffer.contents()
            .bindMemory(to: SIMD3<Float>.self, capacity: resources.normalBuffer.length / MemoryLayout<SIMD3<Float>>.stride)

        XCTAssertEqual(resources.indexCount, mesh.indices.count, file: file, line: line)
        for k in 0..<mesh.indices.count {
            let expectedIdx = Int(mesh.indices[k])
            let gpuIdx = Int(gpuIndices[k])
            XCTAssertEqual(gpuPos[gpuIdx], mesh.positions[expectedIdx], "position mismatch at index \(k)", file: file, line: line)
            XCTAssertEqual(gpuNorm[gpuIdx], mesh.normals[expectedIdx], "normal mismatch at index \(k)", file: file, line: line)
        }
    }

    func testOffsetStepReusesUnchangedFaceVerticesAndCompactsOnOverflow() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }

        let block = try holedBlock()
        let bodyID = BodyID()
        var body = Body(id: bodyID, name: "HoledBlock", euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body.adoptBRep(block))
        XCTAssertNotNil(body.render.faceRanges)

        let cache = GPUResourceCache()
        cache.sync(with: ViewportScene(bodies: [makeDrawable(body: body)]), device: device)
        let initial = try XCTUnwrap(cache.resources(for: bodyID))
        XCTAssertFalse(initial.debugDidPartialUpload)
        XCTAssertEqual(initial.debugLastUploadedVertexCount, body.render.positions.count)
        assertGPUVerticesMatchMesh(initial, mesh: body.render)

        // Offset one wall on a deep copy so unchanged faces share triangulations.
        let copy1 = try XCTUnwrap(OCCTKernel.deepCopy(block))
        let moved1 = try OCCTKernel.offsetFacesResult(
            copy1, at: [SIMD3(2.15, 0.4, 4.1)], distance: -0.2,
            tolerance: OCCTKernel.matchTolerance(for: copy1),
            includeTangent: true, capturingFailure: false).get()
        var updated = Body(id: bodyID, name: "HoledBlock", euclidMesh: Euclid.Mesh([]), revision: 2)
        XCTAssertTrue(updated.adoptBRep(moved1))

        cache.sync(with: ViewportScene(bodies: [makeDrawable(body: updated)]), device: device)
        let afterPartial = try XCTUnwrap(cache.resources(for: bodyID))
        XCTAssertTrue(afterPartial.debugDidPartialUpload)
        XCTAssertGreaterThan(afterPartial.debugLastReusedVertexCount, 0)
        XCTAssertLessThan(afterPartial.debugLastUploadedVertexCount, updated.render.positions.count)
        XCTAssertTrue(afterPartial.positionBuffer === initial.positionBuffer)
        XCTAssertTrue(afterPartial.normalBuffer === initial.normalBuffer)
        assertGPUVerticesMatchMesh(afterPartial, mesh: updated.render)

        // Repeatedly mutate until the 1.5x buffer slack fills up and verify
        // compaction reallocates cleanly with exact vertex parity.
        var rev: UInt64 = 3
        var sawCompaction = false
        var prevPosBuffer = afterPartial.positionBuffer
        for step in 1...12 {
            let d = -0.05 * Double(step)
            let copy = try XCTUnwrap(OCCTKernel.deepCopy(block))
            let moved = try OCCTKernel.offsetFacesResult(
                copy, at: [SIMD3(2.15, 0.4, 4.1)], distance: d,
                tolerance: OCCTKernel.matchTolerance(for: copy),
                includeTangent: true, capturingFailure: false).get()
            var nextBody = Body(id: bodyID, name: "HoledBlock", euclidMesh: Euclid.Mesh([]), revision: rev)
            rev += 1
            XCTAssertTrue(nextBody.adoptBRep(moved))
            cache.sync(with: ViewportScene(bodies: [makeDrawable(body: nextBody)]), device: device)
            let res = try XCTUnwrap(cache.resources(for: bodyID))
            assertGPUVerticesMatchMesh(res, mesh: nextBody.render)
            if !res.debugDidPartialUpload {
                sawCompaction = true
                XCTAssertFalse(res.positionBuffer === prevPosBuffer)
                break
            }
            prevPosBuffer = res.positionBuffer
        }
        XCTAssertTrue(sawCompaction, "expected buffer slack to fill and trigger compaction")
    }
}
#endif
