//
//  OCCTKernel+Loft.swift
//  modlr3d
//
//  The designed loft's kernel side: its solid from `LoftLayout`'s surfaces,
//  and a planar body face read back as a loft section.
//

import Foundation
import simd

nonisolated extension OCCTKernel {

    /// The solid whose walls are exactly the layout's surfaces, caps at both
    /// ends unless it closes on itself. Wall naming rows follow the loft
    /// convention (walls from the first section's profile edges, caps first
    /// and last) when `history` is given.
    static func loftSolid(layout: LoftLayout, history: OCCTShapeHistory? = nil) -> BRepHandle? {
        var walls: [Data] = []
        var rows: [(ordinal: Int32, kind: Int32, sub: Int32, relation: Int32)] = []
        for (f, family) in layout.families.enumerated() {
            for surface in family.columns {
                var flat: [Double] = [Double(surface.uDegree), Double(surface.vDegree),
                                      Double(surface.uBreaks.count), Double(surface.vKnots.count),
                                      Double(surface.poles[0].count), Double(surface.poles.count)]
                flat += surface.uBreaks
                flat += surface.vKnots
                for row in surface.poles { for p in row { flat += [p.x, p.y, p.z, p.w] } }
                walls.append(flat.withUnsafeBytes { Data($0) })
                rows.append((f == 0 ? 0 : Int32(surface.sourceLoop), 1, Int32(surface.sourcePiece + 1), 2))
            }
        }
        var caps: [Data] = []
        if !layout.isPeriodic {
            let last = layout.planes.count - 1
            for (end, s) in [(1, 0), (2, last)] {
                let facing = s == 0 ? -layout.travelNormals[0] : layout.travelNormals[last]
                let origin = layout.planes[s].origin
                var flat: [Double] = [facing.x, facing.y, facing.z, origin.x, origin.y, origin.z,
                                      Double(layout.families.count)]
                for family in layout.families {
                    flat.append(Double(family.columns.count))
                    for surface in family.columns {
                        let poles = surface.sectionPoles[s]
                        flat += [Double(surface.uDegree), Double(surface.uBreaks.count)]
                        flat += surface.uBreaks
                        flat.append(Double(poles.count))
                        for p in poles { flat += [p.x, p.y, p.z, p.w] }
                    }
                }
                caps.append(flat.withUnsafeBytes { Data($0) })
                rows.append((0, 0, Int32(end), 1))
            }
        }
        var indices: NSData?
        let tolerance = max(1e-6, 1e-7 * layout.size)
        guard let shape = OCCTBridge.loftShape(withWalls: walls, caps: caps, tolerance: tolerance,
                                               faceIndices: &indices) else { return nil }
        if let history, let indices {
            let faces: [Int32] = (indices as Data).withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
            var packed: [Int32] = []
            var count = 0
            for (k, face) in faces.enumerated() where face > 0 && k < rows.count {
                let row = rows[k]
                packed += [face, row.ordinal, row.kind, row.sub, row.relation]
                count += 1
            }
            history.rowCount = count
            history.rows = packed.withUnsafeBytes { Data($0) }
            history.truncatedByHeal = false
        }
        return BRepHandle(shape)
    }

    /// A planar face of `handle` (1-based `faceIndex`) as a loft section:
    /// its boundary as profile + holes on the face's plane (normal pointing
    /// out of the body), and the walls around its rim. Nil when it is not
    /// planar.
    static func loftSection(_ handle: BRepHandle, faceIndex: Int) -> LoftSectionInput? {
        guard let data = OCCTBridge.loftFaceBoundary(of: handle.shape, face: faceIndex) else { return nil }
        let v: [Double] = data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        var i = 0
        func next() -> Double { defer { i += 1 }; return i < v.count ? v[i] : 0 }
        func point() -> SIMD3<Double> { SIMD3(next(), next(), next()) }
        let normal = simd_normalize(point())
        let origin = point()
        var x = point()
        x = simd_normalize(x - simd_dot(x, normal) * normal)
        let plane = SketchPlane(origin: origin, xAxis: x, yAxis: simd_cross(normal, x))
        let wireCount = Int(next())
        var profiles: [Profile] = []
        var walls: [[[LoftRimWalls.Sample]]] = []
        var curves: [[[[SIMD3<Double>]]?]] = []
        /// The edge's exact spans in the face's plane, homogeneous.
        func exactSpans() -> [[SIMD3<Double>]]? {
            let count = Int(next())
            let spans = (0..<count).map { _ -> [SIMD3<Double>] in
                (0...Int(next())).map { _ in
                    let q = plane.toLocal(point()), w = next()
                    return SIMD3(q.x * w, q.y * w, w)
                }
            }
            return spans.isEmpty || spans.contains { $0.count < 2 || $0.contains { $0.z <= 0 } } ? nil : spans
        }
        for _ in 0..<wireCount {
            let edgeCount = Int(next())
            var segments: [Profile.Segment] = []
            var loop: [SIMD2<Double>] = []
            var kind: Profile.Kind = .polygonal
            var samples: [[LoftRimWalls.Sample]] = []
            var exact: [[[SIMD3<Double>]]?] = []
            for _ in 0..<edgeCount {
                let edgeKind = Int(next()), pointCount = Int(next())
                let points = (0..<pointCount).map { _ in point() }
                var spans: [[SIMD3<Double>]]?
                switch edgeKind {
                case 0:
                    let a = plane.toLocal(points[0]), b = plane.toLocal(points[1])
                    segments.append(Profile.Segment(start: a, end: b))
                    loop.append(a)
                case 1:
                    let a = plane.toLocal(points[0]), m = plane.toLocal(points[1]), b = plane.toLocal(points[2])
                    segments.append(Profile.Segment(start: a, end: b, mid: m))
                    loop += [a, m]
                case 2:
                    let c = plane.toLocal(points[0]), radius = points[2].x
                    kind = .circle(center: c, radius: radius)
                    loop += (0..<64).map { k in
                        let t = Double(k) / 64 * 2 * Double.pi
                        return c + radius * SIMD2(cos(t), sin(t))
                    }
                default:
                    let local = points.map(plane.toLocal)
                    let closed = simd_distance(local[0], local[local.count - 1]) < 1e-9
                    segments.append(Profile.Segment(start: local[0], end: local[local.count - 1],
                                                    controlPoints: closed ? local.dropLast() : local,
                                                    closed: closed))
                    loop += local.dropLast()
                    spans = exactSpans()
                }
                exact.append(spans)
                let sampleCount = Int(next())
                samples.append((0..<sampleCount).map { _ in
                    LoftRimWalls.Sample(point: point(), tangent: point(), normal: point())
                })
            }
            guard loop.count >= 3 || { if case .circle = kind { return true }; return false }() else { return nil }
            let isCircle: Bool = { if case .circle = kind { return true }; return false }()
            profiles.append(Profile(loop: loop, kind: kind, sourceEntityIDs: [],
                                    segments: isCircle ? [] : segments))
            walls.append(samples)
            curves.append(exact)
        }
        guard let outer = profiles.first else { return nil }
        return LoftSectionInput(profile: outer, holes: Array(profiles.dropFirst()), plane: plane,
                                walls: LoftRimWalls(loops: walls), curves: curves)
    }
}
