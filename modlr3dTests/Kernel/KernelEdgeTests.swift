//
//  KernelEdgeTests.swift
//  modlr3dTests
//
//  A body tessellated from a B-rep draws and picks the kernel's own edges
//  (`RenderMesh.kernelEdgeSegments`), not the mesh's creases: a fillet's
//  tangent edges are edges, a cylinder's seam and the bends inside one
//  curved face are not. Pure values: OCCT shapes and `Body`, no session.
//

import XCTest
import Euclid
import simd
@testable import modlr3d

final class KernelEdgeTests: XCTestCase {

    private func body(_ handle: BRepHandle) throws -> Body {
        var body = Body(name: "B", euclidMesh: .cube(size: 1), revision: 1)
        XCTAssertTrue(body.adoptBRep(handle))
        return body
    }

    private func box() throws -> BRepHandle {
        try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 20, height: 10), placement: .identity))
    }

    /// Whether `edge` runs along the two faces smoothly (no crease).
    private func isTangent(_ edge: SelectableEdge) -> Bool {
        simd_dot(edge.normalA, edge.normalB) > 0.99
    }

    func testABoxKeepsItsTwelveEdges() throws {
        let b = try body(box())
        XCTAssertNotNil(b.render.kernelEdgeSegments)
        let edges = EdgeTopology.selectableEdges(from: b.render)
        XCTAssertEqual(edges.count, 12)
        XCTAssertFalse(edges.contains(where: isTangent))
        XCTAssertEqual(b.edges.segmentCount, 12)
    }

    func testAFilletsTangentEdgesAreDrawnAndPickable() throws {
        let brep = try box()
        var filleted: BRepHandle?
        for edge in 1...12 {
            if case let .success((handle, _)) = OCCTKernel.filletResultWithAncestry(brep, edgeIndices: [edge], radius: 3) {
                filleted = handle; break
            }
        }
        let b = try body(XCTUnwrap(filleted))
        let edges = EdgeTopology.selectableEdges(from: b.render)
        // The two straight lines where the round meets the flat faces.
        let tangent = edges.filter { isTangent($0) && $0.length > 1 }
        XCTAssertEqual(tangent.count, 2, "both tangent edges of the fillet")

        // The crease test alone finds neither.
        var creases = b.render
        creases.kernelEdgeSegments = nil
        XCTAssertFalse(EdgeTopology.selectableEdges(from: creases).contains { isTangent($0) && $0.length > 1 })
    }

    /// The flat face beside a fillet is flat (so a tap there may pick the
    /// fillet's edge), and the fillet is a face of its own.
    func testAFilletIsItsOwnFace() throws {
        let brep = try box()
        var filleted: BRepHandle?
        for edge in 1...12 {
            if case let .success((handle, _)) = OCCTKernel.filletResultWithAncestry(brep, edgeIndices: [edge], radius: 3) {
                filleted = handle; break
            }
        }
        let mesh = try body(XCTUnwrap(filleted)).render
        func normal(_ t: Int) -> SIMD3<Float> {
            let a = mesh.positions[Int(mesh.indices[t * 3])]
            let b = mesh.positions[Int(mesh.indices[t * 3 + 1])]
            let c = mesh.positions[Int(mesh.indices[t * 3 + 2])]
            return simd_normalize(simd_cross(b - a, c - a))
        }
        let axes: [SIMD3<Float>] = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
        func isAxisAligned(_ n: SIMD3<Float>) -> Bool { axes.contains { abs(simd_dot(n, $0)) > 0.9999 } }
        let triangles = 0..<mesh.triangleCount
        let roundTriangle = try XCTUnwrap(triangles.first { !isAxisAligned(normal($0)) })
        let round = try XCTUnwrap(FaceTopology.smoothRegion(in: mesh, seedTriangle: roundTriangle))
        XCTAssertTrue(round.isCurved)
        XCTAssertFalse(round.triangles.contains { isAxisAligned(normal($0)) }, "the fillet stops at its edges")

        // Every flat face reads as flat, including the two beside the fillet.
        for t in triangles where isAxisAligned(normal(t)) {
            let flat = try XCTUnwrap(FaceTopology.smoothRegion(in: mesh, seedTriangle: t))
            XCTAssertFalse(flat.isCurved, "triangle \(t)")
        }
    }

    func testACylinderDrawsOnlyItsRims() throws {
        let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 5, height: 8), placement: .identity))
        let b = try body(cyl)
        let segments = try XCTUnwrap(b.render.kernelEdgeSegments)
        XCTAssertFalse(segments.isEmpty)
        let ys = Set(segments.map { ($0.y * 1000).rounded() })
        XCTAssertEqual(ys.count, 2, "every line lies on a rim: no seam down the side")
        var i = 0
        while i < segments.count {
            XCTAssertEqual(segments[i].y, segments[i + 1].y, accuracy: 1e-4, "no segment climbs the wall")
            i += 2
        }
    }

    func testSegmentsOffTheMeshAreRefused() throws {
        let b = try body(box())
        let segments = try XCTUnwrap(b.render.kernelEdgeSegments)
        XCTAssertNotNil(RenderMesh.matchingKernelEdges(segments, on: b.render))
        let moved = segments.map { $0 + SIMD3<Float>(0.5, 0, 0) }
        XCTAssertNil(RenderMesh.matchingKernelEdges(moved, on: b.render))
        XCTAssertNil(RenderMesh.matchingKernelEdges([], on: b.render))
    }

    func testNewPositionsDropTheKernelEdges() throws {
        var render = try body(box()).render
        XCTAssertNotNil(render.kernelEdgeSegments)
        render.positions = render.positions.map { $0 * 2 }
        XCTAssertNil(render.kernelEdgeSegments, "edges read off the old positions")
    }

    /// A reopened body: a mesh-free copy tessellated the same way gives the
    /// edges of the stored mesh.
    func testAReloadedBRepFindsTheSameEdges() throws {
        let brep = try box()
        let b = try body(brep)
        let reloaded = try XCTUnwrap(OCCTKernel.deserialize(XCTUnwrap(OCCTKernel.serialize(brep))))
        let data = try XCTUnwrap(OCCTKernel.kernelEdgeData(from: reloaded, remesh: true))
        XCTAssertEqual(data.ids.count * 2, data.segments.count)
        let validIDs = Set(OCCTKernel.edgeFaceAdjacency(reloaded).map(\.edge))
        for id in data.ids {
            XCTAssertTrue(validIDs.contains(Int(id)))
        }
        XCTAssertNotNil(RenderMesh.matchingKernelEdgeData(data, on: b.render))
    }

    func testEdgeIDsAreParallelToSegmentsAndMatchAdjacency() throws {
        let boxBrep = try box()
        let cylBrep = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 5, height: 8), placement: .identity))
        var filletedBox: BRepHandle?
        for edge in 1...12 {
            if case let .success((handle, _)) = OCCTKernel.filletResultWithAncestry(boxBrep, edgeIndices: [edge], radius: 3) {
                filletedBox = handle; break
            }
        }
        let fixtures: [(String, BRepHandle)] = [
            ("box", boxBrep),
            ("cylinder", cylBrep),
            ("filletedBox", try XCTUnwrap(filletedBox)),
        ]
        for (label, brep) in fixtures {
            let b = try body(brep)
            let segments = try XCTUnwrap(b.render.kernelEdgeSegments, label)
            let ids = try XCTUnwrap(b.render.kernelEdgeIDs, label)
            XCTAssertEqual(ids.count * 2, segments.count, label)
            let validIDs = Set(OCCTKernel.edgeFaceAdjacency(brep).map(\.edge))
            let edges = EdgeTopology.selectableEdges(from: b.render)
            XCTAssertFalse(edges.isEmpty, label)
            for edge in edges {
                let id = try XCTUnwrap(edge.kernelEdge, label)
                XCTAssertTrue(validIDs.contains(id), "\(label) edge id \(id) missing from adjacency")
            }
        }
    }

    func testCylinderRimsGiveTwoDistinctIDsAndBoxGivesTwelve() throws {
        let cyl = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 5, height: 8), placement: .identity))
        let cylBody = try body(cyl)
        let cylEdges = EdgeTopology.selectableEdges(from: cylBody.render)
        XCTAssertGreaterThan(cylEdges.count, 2)
        let cylIDs = Set(cylEdges.compactMap(\.kernelEdge))
        XCTAssertEqual(cylIDs.count, 2)
        XCTAssertEqual(EdgeTopology.distinctEdgeCount(cylEdges), 2)

        let seed = try XCTUnwrap(cylEdges.first)
        let seedID = try XCTUnwrap(seed.kernelEdge)
        let chain = EdgeTopology.smoothChain(containing: seed, in: cylEdges)
        let expectedCount = cylEdges.filter { $0.kernelEdge == seedID }.count
        XCTAssertEqual(chain.count, expectedCount)
        XCTAssertTrue(chain.allSatisfy { $0.kernelEdge == seedID })

        let boxBody = try body(try box())
        let boxEdges = EdgeTopology.selectableEdges(from: boxBody.render)
        XCTAssertEqual(Set(boxEdges.compactMap(\.kernelEdge)).count, 12)
        XCTAssertEqual(EdgeTopology.distinctEdgeCount(boxEdges), 12)
    }

    func testBlendByIDsMatchesMidpointRouteAndMakesNoNearestEdgeCalls() throws {
        #if DEBUG
        OCCTBridge.debugResetNearestEdgeIndexCallCount()
        defer { OCCTBridge.debugResetNearestEdgeIndexCallCount() }
        #endif

        func d3(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(v.x), Double(v.y), Double(v.z)) }
        func requireBlend(_ result: Result<BRepHandle, OCCTOpError>, _ label: String) throws -> BRepHandle {
            switch result {
            case let .success(h): return h
            case let .failure(err):
                XCTFail("\(label) failed: \(err.message)")
                throw err
            }
        }

        // 1. Box edge (fillet & chamfer).
        let boxBrep = try box()
        let boxEdges = EdgeTopology.selectableEdges(from: try body(boxBrep).render).filter(\.isConvex)
        let boxEdge = try XCTUnwrap(boxEdges.first)
        let boxID = try XCTUnwrap(boxEdge.kernelEdge)
        let boxTol = OCCTKernel.matchTolerance(for: boxBrep)
        let boxGeom = OCCTKernel.edgeGeometry(boxBrep, meshEdges: boxEdges, tolerance: boxTol)
        XCTAssertEqual(boxGeom.count, 12)
        let boxFilletByID = try requireBlend(OCCTKernel.filletResult(boxBrep, edgeIndices: [boxID], radius: 2), "boxFilletByID")
        let boxChamferByID = try requireBlend(OCCTKernel.chamferResult(boxBrep, edgeIndices: [boxID], distance: 1.5), "boxChamferByID")

        // 2. Cylinder rim (fillet).
        let cylBrep = try XCTUnwrap(OCCTKernel.primitiveShape(.cylinder(radius: 5, height: 8), placement: .identity))
        let cylEdges = EdgeTopology.selectableEdges(from: try body(cylBrep).render)
        let cylEdge = try XCTUnwrap(cylEdges.first)
        let cylID = try XCTUnwrap(cylEdge.kernelEdge)
        let cylTol = OCCTKernel.matchTolerance(for: cylBrep)
        let cylGeom = OCCTKernel.edgeGeometry(cylBrep, meshEdges: cylEdges, tolerance: cylTol)
        XCTAssertEqual(cylGeom.count, 2)
        let cylFilletByID = try requireBlend(OCCTKernel.filletResult(cylBrep, edgeIndices: [cylID], radius: 1), "cylFilletByID")

        // 3. Holed-block fixture convex rim (fillet).
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Captures/holed-block-wall-past-holes/shape.brep")
        let stored = BRepHandle(try XCTUnwrap(OCCTBridge.rawShape(fromSerialized: try Data(contentsOf: url))))
        let blockBrep = try XCTUnwrap(OCCTKernel.deserialize(try XCTUnwrap(OCCTKernel.serialize(stored))))
        let blockEdges = EdgeTopology.selectableEdges(from: try body(blockBrep).render)
        let blockTol = OCCTKernel.matchTolerance(for: blockBrep)
        let blockGeom = OCCTKernel.edgeGeometry(blockBrep, meshEdges: blockEdges, tolerance: blockTol)
        XCTAssertFalse(blockGeom.isEmpty)
        let blockCounts = Dictionary(grouping: blockEdges.compactMap(\.kernelEdge), by: { $0 })
        let blockRim = try XCTUnwrap(blockEdges.first { edge in
            edge.isConvex
                && simd_dot(edge.normalA, edge.normalB) < 0.5
                && (edge.kernelEdge.map { (blockCounts[$0]?.count ?? 0) > 4 } ?? false)
        })
        let blockRimID = try XCTUnwrap(blockRim.kernelEdge)
        let blockFilletByID = try requireBlend(OCCTKernel.filletResult(blockBrep, edgeIndices: [blockRimID], radius: 0.08), "blockFilletByID")

        #if DEBUG
        XCTAssertEqual(OCCTBridge.debugNearestEdgeIndexCallCount, 0)
        #endif

        // Compare volumes against the midpoint-based route.
        let boxFilletByMid = try requireBlend(OCCTKernel.filletResult(boxBrep, at: [d3(boxEdge.midpoint)], radius: 2, tolerance: boxTol), "boxFilletByMid")
        let boxChamferByMid = try requireBlend(OCCTKernel.chamferResult(boxBrep, at: [d3(boxEdge.midpoint)], distance: 1.5, tolerance: boxTol), "boxChamferByMid")
        let cylFilletByMid = try requireBlend(OCCTKernel.filletResult(cylBrep, at: [d3(cylEdge.midpoint)], radius: 1, tolerance: cylTol), "cylFilletByMid")
        let blockFilletByMid = try requireBlend(OCCTKernel.filletResult(blockBrep, at: [d3(blockRim.midpoint)], radius: 0.08, tolerance: blockTol), "blockFilletByMid")

        XCTAssertEqual(OCCTKernel.volume(boxFilletByID), OCCTKernel.volume(boxFilletByMid), accuracy: 1e-4)
        XCTAssertEqual(OCCTKernel.volume(boxChamferByID), OCCTKernel.volume(boxChamferByMid), accuracy: 1e-4)
        XCTAssertEqual(OCCTKernel.volume(cylFilletByID), OCCTKernel.volume(cylFilletByMid), accuracy: 1e-4)
        XCTAssertEqual(OCCTKernel.volume(blockFilletByID), OCCTKernel.volume(blockFilletByMid), accuracy: 1e-4)
    }

    func testClearingSegmentsOrUpdatingPositionsClearsEdgeIDs() throws {
        let brep = try box()
        var render1 = try body(brep).render
        XCTAssertNotNil(render1.kernelEdgeIDs)
        render1.positions = render1.positions.map { $0 * 2 }
        XCTAssertNil(render1.kernelEdgeSegments)
        XCTAssertNil(render1.kernelEdgeIDs)

        var render2 = try body(brep).render
        XCTAssertNotNil(render2.kernelEdgeIDs)
        render2.kernelEdgeSegments = nil
        XCTAssertNil(render2.kernelEdgeIDs)

        // Old-document fallback: kernelEdgeSegments present, kernelEdgeIDs == nil.
        var fallback = try body(brep).render
        fallback.kernelEdgeIDs = nil
        let edges = EdgeTopology.selectableEdges(from: fallback)
        XCTAssertEqual(edges.count, 12)
        XCTAssertTrue(edges.allSatisfy { $0.kernelEdge == nil })
        XCTAssertEqual(EdgeTopology.distinctEdgeCount(edges), 12)
        #if DEBUG
        OCCTBridge.debugResetNearestEdgeIndexCallCount()
        defer { OCCTBridge.debugResetNearestEdgeIndexCallCount() }
        #endif
        let geom = OCCTKernel.edgeGeometry(brep, meshEdges: edges, tolerance: OCCTKernel.matchTolerance(for: brep))
        XCTAssertEqual(geom.count, 12)
        #if DEBUG
        XCTAssertEqual(OCCTBridge.debugNearestEdgeIndexCallCount, 12)
        #endif
    }
}
