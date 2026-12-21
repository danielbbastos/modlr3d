//
//  SketchConnectivity.swift
//  modlr3d
//
//  Endpoint connectivity over sketch entities (plan §B6): double-tapping an
//  entity selects its whole connected chain. Lines and arcs connect through
//  shared endpoints (within the profile weld tolerance); closed entities (circles, rects, ellipses,
//  polygons) have no endpoints and form single-entity islands.
//

import Foundation
import simd

nonisolated extension ProfileDetector {

    /// IDs of every entity endpoint-connected to `startID` (including it).
    /// Unknown IDs return just themselves.
    static func connectedEntityIDs(
        from startID: UUID, in entities: [SketchEntity]
    ) -> Set<UUID> {
        func endpoints(of entity: SketchEntity) -> [SIMD2<Double>] {
            switch entity {
            case let .line(_, a, b):
                return [a, b]
            case let .arc(_, center, radius, startAngle, endAngle):
                return [
                    SketchEntity.arcPoint(center: center, radius: radius, angle: startAngle),
                    SketchEntity.arcPoint(center: center, radius: radius, angle: endAngle),
                ]
            case let .spline(_, points, closed):
                // An OPEN spline chains through its first/last fit points, so it
                // can close a profile together with lines and arcs; a closed one
                // is a loop on its own, like a circle.
                guard !closed, let first = points.first, let last = points.last,
                      points.count >= 2 else { return [] }
                return [first, last]
            case .rect, .circle, .ellipse, .polygon:
                return [] // closed: no endpoints to chain through
            }
        }

        // Endpoints join within the same weld tolerance profile detection
        // uses, so a contour that fills as one region also selects as one
        // (solver residue and arc trig leave ends a hair apart). A grid of
        // weld-sized cells finds the near ends without comparing all pairs.
        let tolerance = endpointWeldTolerance
        struct Cell: Hashable { let x, y: Int64 }
        func cell(_ p: SIMD2<Double>) -> Cell {
            Cell(x: Int64((p.x / tolerance).rounded(.down)), y: Int64((p.y / tolerance).rounded(.down)))
        }
        var ends: [(point: SIMD2<Double>, id: UUID)] = []
        var endsInCell: [Cell: [Int]] = [:]
        var endsOfEntity: [UUID: [Int]] = [:]
        for entity in entities {
            for point in endpoints(of: entity) {
                let index = ends.count
                ends.append((point, entity.id))
                endsInCell[cell(point), default: []].append(index)
                endsOfEntity[entity.id, default: []].append(index)
            }
        }
        func neighbors(of index: Int) -> [UUID] {
            let point = ends[index].point
            let home = cell(point)
            var found: [UUID] = []
            for dx in -1...1 {
                for dy in -1...1 {
                    for other in endsInCell[Cell(x: home.x + Int64(dx), y: home.y + Int64(dy))] ?? []
                    where simd_distance(ends[other].point, point) <= tolerance {
                        found.append(ends[other].id)
                    }
                }
            }
            return found
        }

        var visited: Set<UUID> = [startID]
        var queue = [startID]
        while let id = queue.popLast() {
            for end in endsOfEntity[id] ?? [] {
                for neighbor in neighbors(of: end) where !visited.contains(neighbor) {
                    visited.insert(neighbor)
                    queue.append(neighbor)
                }
            }
        }
        return visited
    }
}
