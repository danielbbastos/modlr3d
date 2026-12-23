//
//  MeshRimBlendTests.swift
//  modlr3dTests
//
//  A blend on the rim of a mesh-only cylinder used to stop the app on Euclid's
//  watertight assertion in 2 of 25 launches, and in Release left a hole,
//  inverted faces and a wrong volume. The picked edges came from the Float32
//  render mesh, a hair off the Double mesh being cut (see
//  `KernelOps.readBack`).
//
//  Only the order the rim's segments arrive in made it look random: that order
//  follows a dictionary, so it changes per process. The order test pins orders
//  that failed; without the fix it stops the test process on that assertion.
//

import XCTest
import SwiftData
import simd
import Euclid
@testable import modlr3d

final class MeshRimBlendTests: XCTestCase {

    /// Never freed, on purpose: see `SelectionTests.retainedViewModels`.
    @MainActor private static var retainedViewModels: [EditorViewModel] = []

    private let primitive = PrimitiveSpec.cylinder(radius: 1.5, height: 2)

    private func d3(_ v: SIMD3<Float>) -> SIMD3<Double> {
        SIMD3(Double(v.x), Double(v.y), Double(v.z))
    }

    /// The cylinder's mesh, built where `placement` puts it.
    private func body(_ placement: Euclid.Transform = .identity) -> Body {
        Body(name: "c", euclidMesh: Euclid.Mesh.primitive(primitive).transformed(by: placement),
             revision: 1)
    }

    /// Tilted and 140 mm from the origin, where Float32 is a hundred times
    /// coarser than beside it.
    private let farAway = Euclid.Transform(
        rotation: Rotation(simd_quatd(angle: 0.56, axis: simd_normalize(SIMD3(1, 0.6, 0.7)))),
        translation: Vector(137, -4.1, 8.3))

    /// The top rim as the app picks it, but always in the same order: by
    /// angle, head to tail, cap normal first.
    private func topRim(of body: Body, _ placement: Euclid.Transform = .identity) -> [BlendEdgeSpec] {
        func axis(_ v: Vector) -> SIMD3<Double> { EuclidBridge.simd(v.rotated(by: placement.rotation)) }
        let x = axis(Vector(1, 0, 0)), up = axis(Vector(0, 1, 0)), z = axis(Vector(0, 0, 1))
        let top = EuclidBridge.simd(Vector(0, 2, 0).transformed(by: placement))
        func angle(_ spec: BlendEdgeSpec) -> Double {
            let p = (spec.p0 + spec.p1) / 2 - top
            return atan2(simd_dot(p, x), simd_dot(p, z))
        }
        return EdgeTopology.selectableEdges(from: body.render)
            .map { edge -> BlendEdgeSpec in
                BlendEdgeSpec(p0: d3(edge.start), p1: d3(edge.end),
                              normalA: d3(edge.normalA), normalB: d3(edge.normalB),
                              isConvex: edge.isConvex)
            }
            .filter { simd_dot($0.p0 - top, up) > -0.01 }
            .map { spec in
                let forward = simd_dot(simd_cross(spec.p0 - top, spec.p1 - top), up) > 0
                let oriented = forward ? spec : spec.reversed()
                return simd_dot(spec.normalA, up) > 0.5 ? oriented : oriented.swappingFaces()
            }
            .sorted { angle($0) < angle($1) }
    }

    /// The same rim started at segment `start`, walked either way round.
    private func order(_ rim: [BlendEdgeSpec], start: Int, reversed: Bool, swapped: Bool)
        -> [BlendEdgeSpec] {
        var specs = reversed ? rim.reversed().map { $0.reversed() } : rim
        specs = Array(specs[start...] + specs[..<start])
        return swapped ? specs.map { $0.swappingFaces() } : specs
    }

    func testPickedRimIsReadBackOffTheMesh() {
        for placement in [Euclid.Transform.identity, farAway] {
            let body = body(placement)
            let mesh = body.euclidMesh()
            let rim = topRim(of: body, placement)
            XCTAssertEqual(rim.count, 48)
            let vertices = Set(mesh.polygons.flatMap {
                $0.vertices.map { EuclidBridge.simd($0.position) }
            })
            let normals = Set(mesh.polygons.map { EuclidBridge.simd($0.plane.normal) })
            func foreign(_ specs: [BlendEdgeSpec]) -> Int {
                specs.flatMap { [$0.p0, $0.p1] }.filter { !vertices.contains($0) }.count
                    + specs.flatMap { [$0.normalA, $0.normalB] }.filter { !normals.contains($0) }.count
            }

            XCTAssertGreaterThan(foreign(rim), 0, "picked edges are Float32: the case under test")
            let read = KernelOps.readBack(rim, from: mesh)
            XCTAssertEqual(foreign(read), 0)
            for (was, now) in zip(rim, read) {
                XCTAssertLessThan(simd_length(was.p0 - now.p0), 1e-4)
                XCTAssertGreaterThan(simd_dot(simd_normalize(was.normalB), now.normalB), 0.999,
                                     "its own facet, not the next one round")
            }
        }
    }

    func testAnEdgeTheMeshDoesNotHaveIsLeftAlone() {
        let stray = BlendEdgeSpec(p0: SIMD3(0.1, 0.2, 0.3), p1: SIMD3(0.4, 0.5, 0.6),
                                  normalA: SIMD3(0, 1, 0), normalB: SIMD3(1, 0, 0), isConvex: false)
        let kept = KernelOps.readBack([stray], from: body().euclidMesh())[0]
        XCTAssertEqual(kept.p0, stray.p0)
        XCTAssertEqual(kept.p1, stray.p1)
        XCTAssertEqual(kept.normalA, stray.normalA)
        XCTAssertEqual(kept.normalB, stray.normalB)
        XCTAssertFalse(kept.isConvex)
    }

    /// Orders that failed before the edges were read back: the first four as a
    /// fillet, the last two as a chamfer. Far from the origin every order did.
    private let failingOrders: [(start: Int, reversed: Bool, swapped: Bool)] = [
        (15, false, false), (5, true, false), (17, false, true), (5, true, true),
        (0, false, false), (7, false, false),
    ]

    func testRimBlendIsClosedWhateverTheSegmentOrder() {
        checkRimBlend(at: .identity, orders: failingOrders[...])
    }

    func testRimBlendIsClosedFarFromTheOrigin() {
        checkRimBlend(at: farAway, orders: failingOrders[..<3])
    }

    private func checkRimBlend(at placement: Euclid.Transform,
                               orders: ArraySlice<(start: Int, reversed: Bool, swapped: Bool)>) {
        let body = body(placement)
        let rim = topRim(of: body, placement)
        let mesh = body.euclidMesh()
        // What each blend leaves of the 48-sided cylinder.
        for (isFillet, expected) in [(true, 12.3445), (false, 10.4421)] {
            for (start, reversed, swapped) in orders {
                let out = KernelOps.blendEdges(
                    mesh: mesh,
                    edges: order(rim, start: start, reversed: reversed, swapped: swapped),
                    amount: 1, isFillet: isFillet)
                let label = "fillet \(isFillet), start \(start), reversed \(reversed), swapped \(swapped)"
                // Rebuilt from its polygons: `out` carries Euclid's own claim,
                // which is what was wrong.
                XCTAssertTrue(Euclid.Mesh(out.polygons).isWatertight, label)
                XCTAssertEqual(out.signedVolume, expected, accuracy: 1e-3, label)
            }
        }
    }

    /// The tap that found it. The segment order here is the process's own, so
    /// one pass proves little: run it relaunched, many times, to look for a
    /// new failing order.
    @MainActor
    func testTappingAMeshCylinderRimBuildsAClosedFillet() throws {
        // Full app schema, as in SelectionTests, so the container doesn't
        // fight the host app's registered entities.
        let schema = Schema([
            Project.self, PersistedBody.self, PersistedSketch.self,
            PersistedPlane.self, PersistedImage.self, PersistedSymbol.self,
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let project = Project(name: "Rim Blend Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retainedViewModels.append(vm)
        var document = vm.session.document
        vm.session.perform(AddBodyCommand(body: Body(
            name: "Cylinder", primitive: primitive, euclidMesh: .primitive(primitive),
            revision: document.nextRevision())))

        vm.handle(.tap(ray: Ray(origin: SIMD3(1.47, 10, 0), direction: SIMD3(0, -1, 0))))

        XCTAssertEqual(vm.mode, .pickingBlendEdges(.fillet))
        XCTAssertEqual(vm.blendSelectedEdges.count, 48, "the whole rim")
        // The tap builds a 1 mm fillet, then drops to no size until a drag.
        vm.blendValue = 1
        let preview = try XCTUnwrap(vm.blendPreview, vm.blendPreviewFailure ?? "")
        XCTAssertTrue(Euclid.Mesh(preview.euclidMesh().polygons).isWatertight)
    }
}
