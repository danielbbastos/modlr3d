import XCTest
@testable import modlr3d

/// The Reference and Modify columns' glyphs, and the Reference labels.
@MainActor
final class ReferenceToolIconTests: XCTestCase {
    /// Every corner a scene draws, in the 44×44 glyph.
    private func corners(_ scene: ReferenceIconScene) -> [CGPoint] {
        scene.parts.flatMap { part -> [CGPoint] in
            switch part {
            case let .box(a, b, _):
                return [a.x, b.x].flatMap { x in [a.y, b.y].flatMap { y in [a.z, b.z].map { z in
                    scene.project(SIMD3(x, y, z))
                } } }
            case let .cylinder(radius, bottom, top):
                let rx = radius * scene.scale * 1.2247
                return [bottom, top].flatMap { z -> [CGPoint] in
                    let c = scene.project(SIMD3(0.5, 0.5, z))
                    return [CGPoint(x: c.x - rx, y: c.y), CGPoint(x: c.x + rx, y: c.y),
                            CGPoint(x: c.x, y: c.y - rx * 0.577), CGPoint(x: c.x, y: c.y + rx * 0.577)]
                }
            case let .plane(points, _), let .face(points, _, _), let .line(points, _, _, _):
                return points.map(scene.project)
            case let .rim(loops): return loops.joined().map(scene.project)
            case let .wall(footprint, z):
                return footprint.flatMap { p in [z.lowerBound, z.upperBound].map {
                    scene.project(SIMD3(p.x, p.y, $0))
                } }
            case let .tube(points, radius):
                let r = radius * scene.scale * 1.2247
                return points.flatMap { point -> [CGPoint] in
                    let c = scene.project(point)
                    return [CGPoint(x: c.x - r, y: c.y), CGPoint(x: c.x + r, y: c.y),
                            CGPoint(x: c.x, y: c.y - r), CGPoint(x: c.x, y: c.y + r)]
                }
            case let .floor(points), let .edge(points), let .curve(points), let .arc(points), let .guide(points),
                 let .turn(points):
                return points.map(scene.project)
            case let .axis(a, b, _), let .arrow(a, b): return [a, b].map(scene.project)
            case let .dot(p, radius), let .badge(p, radius):
                let c = scene.project(p)
                return [CGPoint(x: c.x - radius, y: c.y - radius), CGPoint(x: c.x + radius, y: c.y + radius)]
            case let .spark(c, radius):
                return [CGPoint(x: c.x - radius, y: c.y - radius), CGPoint(x: c.x + radius, y: c.y + radius)]
            }
        }
    }

    func testEveryGlyphStaysInsideItsCell() {
        XCTAssertEqual(ReferenceToolIconKind.all.count,
                       2 + PlaneConstruction.allCases.count + AxisConstruction.allCases.count)
        let scenes = ReferenceToolIconKind.all.map { ("\($0)", ReferenceIconScene.scene(for: $0)) }
            + ModifyToolIconKind.allCases.map { ("\($0)", ReferenceIconScene.scene(for: $0)) }
        for (kind, scene) in scenes {
            let points = corners(scene)
            XCTAssertFalse(points.isEmpty, "\(kind)")
            for p in points {
                XCTAssertTrue((1...43).contains(p.x) && (1...43).contains(p.y), "\(kind) reaches \(p)")
            }
            // And fills it: no glyph reads smaller than the rest.
            let width = points.map(\.x).max()! - points.map(\.x).min()!
            let height = points.map(\.y).max()! - points.map(\.y).min()!
            XCTAssertGreaterThan(max(width, height), 28, "\(kind)")
        }
    }

    /// A label names its construction alone: no two rows of a list read alike.
    func testRailLabelsAreShortAndDistinct() {
        let planes = PlaneConstruction.allCases.map(\.railLabel), axes = AxisConstruction.allCases.map(\.railLabel)
        XCTAssertEqual(Set(planes.map(\.title)).count, planes.count)
        XCTAssertEqual(Set(axes.map(\.title)).count, axes.count)
        for label in planes + axes { XCTAssertLessThanOrEqual(label.title.count, 22, label.title) }
        XCTAssertEqual(PlaneConstruction.throughEdgeAtAngle.railLabel.mode, "at angle")
        XCTAssertNil(PlaneConstruction.offset.railLabel.mode)
    }
}
