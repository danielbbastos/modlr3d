//
//  RotateAroundAxisState.swift
//  modlr3d
//
//  Pure-value state and tap-routing table for the Rotate Around Axis tool:
//  picked items (bodies, faces, edges), active axis, angle, copy toggle,
//  and status/instruction text. Testable without an editor.
//

import Foundation
import simd

nonisolated struct RotateAroundAxisState: Equatable {
    enum Target: Equatable {
        case body(BodyID)
        case face(MixedPick.FaceItem)
        case edge(MixedPick.EdgeItem)

        var bodyID: BodyID {
            switch self {
            case .body(let id): return id
            case .face(let face): return face.bodyID
            case .edge(let edge): return edge.bodyID
            }
        }
    }

    struct Item: Equatable {
        var target: Target
        var anchor: SIMD3<Double>
        /// Edges only: tracks whether this edge was demoted from the axis,
        /// so its next tap/badge removes it instead of promoting back to axis.
        var hasBeenAxis: Bool = false
        var straightPoint: SIMD3<Double>?
        var straightDirection: SIMD3<Double>?
        var source: ConstructionSource?

        init(
            target: Target,
            anchor: SIMD3<Double>,
            hasBeenAxis: Bool = false,
            straightPoint: SIMD3<Double>? = nil,
            straightDirection: SIMD3<Double>? = nil,
            source: ConstructionSource? = nil
        ) {
            self.target = target
            self.anchor = anchor
            self.hasBeenAxis = hasBeenAxis
            self.straightPoint = straightPoint
            if let straightDirection {
                self.straightDirection = RotateAroundAxisState.normalizedIfNonZero(straightDirection)
            } else {
                self.straightDirection = nil
            }
            self.source = source
        }
    }

    struct Axis: Equatable {
        var source: ConstructionSource
        var point: SIMD3<Double>
        /// Unit direction (normalized on construction when non-zero).
        var direction: SIMD3<Double>
        /// Set only when the axis is a body edge.
        var edge: MixedPick.EdgeItem?
        var anchor: SIMD3<Double>
        /// Optional display label for chips/UI (e.g. "X axis", axis name).
        var label: String?

        init(
            source: ConstructionSource,
            point: SIMD3<Double>,
            direction: SIMD3<Double>,
            edge: MixedPick.EdgeItem? = nil,
            anchor: SIMD3<Double>,
            label: String? = nil
        ) {
            self.source = source
            self.point = point
            self.direction = RotateAroundAxisState.normalizedIfNonZero(direction)
            self.edge = edge
            self.anchor = anchor
            self.label = label
        }
    }

    var items: [Item] = []
    var axis: Axis?
    var angleDegrees: Double = 0
    var copy: Bool = false
    var failureMessage: String?
    var isComputing: Bool = false

    // MARK: - Derived State

    var hasFaceOrEdgeItem: Bool {
        items.contains {
            switch $0.target {
            case .face, .edge: return true
            case .body: return false
            }
        }
    }

    var canCopy: Bool {
        !items.isEmpty && !hasFaceOrEdgeItem
    }

    var hasPreview: Bool {
        !items.isEmpty && axis != nil
    }

    var isNoChangeAngle: Bool {
        guard angleDegrees.isFinite else { return true }
        return abs(angleDegrees.remainder(dividingBy: 360.0)) < 1e-6
    }

    var canApply: Bool {
        hasPreview && !isNoChangeAngle && failureMessage == nil && !isComputing
    }

    var bodyCount: Int {
        items.count(where: {
            if case .body = $0.target { return true }
            return false
        })
    }

    var faceCount: Int {
        items.count(where: {
            if case .face = $0.target { return true }
            return false
        })
    }

    var edgeCount: Int {
        items.count(where: {
            if case .edge = $0.target { return true }
            return false
        })
    }

    var instruction: String {
        switch (items.isEmpty, axis == nil) {
        case (true, true):
            return L("Tap what to rotate, and an edge or axis to rotate around")
        case (false, true):
            return L("Tap an edge or axis to rotate around")
        case (true, false):
            return L("Tap bodies, faces or edges to rotate")
        case (false, false):
            return L("Drag the handle or type an angle")
        }
    }

    // MARK: - Tap Table

    /// Routes an edge tap (`direction != nil` for straight, `nil` for curved).
    mutating func tapEdge(
        _ edge: MixedPick.EdgeItem,
        point: SIMD3<Double>,
        direction: SIMD3<Double>?,
        anchor: SIMD3<Double>,
        source: ConstructionSource? = nil
    ) {
        if let currentAxisEdge = axis?.edge, Self.sameEdge(currentAxisEdge, edge) {
            tapAxisBadge()
            return
        }

        if let index = items.firstIndex(where: {
            if case .edge(let existing) = $0.target {
                return Self.sameEdge(existing, edge)
            }
            return false
        }) {
            tapItemBadge(at: index)
            return
        }

        if let direction {
            let resolvedSource = source ?? Self.defaultEdgeSource(for: edge)
            if axis == nil {
                axis = Axis(
                    source: resolvedSource,
                    point: point,
                    direction: direction,
                    edge: edge,
                    anchor: anchor
                )
            } else {
                items.append(Item(
                    target: .edge(edge),
                    anchor: anchor,
                    hasBeenAxis: false,
                    straightPoint: point,
                    straightDirection: direction,
                    source: resolvedSource
                ))
                copy = false
            }
        } else {
            items.append(Item(
                target: .edge(edge),
                anchor: anchor,
                hasBeenAxis: false
            ))
            copy = false
        }
    }

    mutating func tapItemBadge(at index: Int) {
        guard items.indices.contains(index) else { return }
        let item = items[index]
        switch item.target {
        case .edge(let edgeItem):
            if !item.hasBeenAxis,
               let point = item.straightPoint,
               let direction = item.straightDirection {
                items.remove(at: index)
                let resolvedSource = item.source ?? Self.defaultEdgeSource(for: edgeItem)
                axis = Axis(
                    source: resolvedSource,
                    point: point,
                    direction: direction,
                    edge: edgeItem,
                    anchor: item.anchor
                )
            } else {
                items.remove(at: index)
            }
        case .face, .body:
            items.remove(at: index)
        }
    }

    mutating func tapAxisBadge() {
        guard let currentAxis = axis else { return }
        if let edge = currentAxis.edge {
            items.append(Item(
                target: .edge(edge),
                anchor: currentAxis.anchor,
                hasBeenAxis: true,
                straightPoint: currentAxis.point,
                straightDirection: currentAxis.direction,
                source: currentAxis.source
            ))
            copy = false
            axis = nil
        } else {
            axis = nil
        }
    }

    /// Completely clears the axis without converting an edge axis into an item.
    mutating func clearAxis() {
        axis = nil
    }

    /// Picks or toggles a non-edge axis line (world X/Y/Z, construction axis, or sketch line).
    mutating func tapAxisLine(_ newAxis: Axis) {
        if let current = axis,
           current.edge == nil,
           current.source.isSame(as: newAxis.source, tolerance: 1e-6) {
            axis = nil
            return
        }
        var normalized = newAxis
        normalized.direction = Self.normalizedIfNonZero(newAxis.direction)
        axis = normalized
    }

    mutating func tapFace(_ face: MixedPick.FaceItem, anchor: SIMD3<Double>) {
        let pickedTriangles = Set(face.triangles)
        if let index = items.firstIndex(where: {
            if case .face(let existing) = $0.target {
                return existing.bodyID == face.bodyID && Set(existing.triangles) == pickedTriangles
            }
            return false
        }) {
            items.remove(at: index)
            return
        }

        if items.contains(where: {
            if case .body(let id) = $0.target { return id == face.bodyID }
            return false
        }) {
            return
        }

        items.append(Item(target: .face(face), anchor: anchor))
        copy = false
    }

    mutating func doubleTapFace(_ face: MixedPick.FaceItem, bodyAnchor: SIMD3<Double>) {
        doubleTapBody(face.bodyID, anchor: bodyAnchor)
    }

    mutating func doubleTapBody(_ bodyID: BodyID, anchor: SIMD3<Double>) {
        if let index = items.firstIndex(where: {
            if case .body(let id) = $0.target { return id == bodyID }
            return false
        }) {
            items.remove(at: index)
            return
        }

        items.removeAll { item in
            switch item.target {
            case .face(let face): return face.bodyID == bodyID
            case .edge(let edge): return edge.bodyID == bodyID
            case .body: return false
            }
        }
        items.append(Item(target: .body(bodyID), anchor: anchor))
    }

    // MARK: - Options Chip Removals

    mutating func removeBodyItem(_ bodyID: BodyID) {
        items.removeAll {
            if case .body(let id) = $0.target { return id == bodyID }
            return false
        }
    }

    mutating func removeItems(for bodyID: BodyID) {
        items.removeAll { $0.target.bodyID == bodyID }
    }

    mutating func removeFaces() {
        items.removeAll {
            if case .face = $0.target { return true }
            return false
        }
    }

    mutating func removeEdges() {
        items.removeAll {
            if case .edge = $0.target { return true }
            return false
        }
    }

    mutating func removeBodies() {
        items.removeAll {
            if case .body = $0.target { return true }
            return false
        }
    }

    // MARK: - Helpers

    static func sameEdge(_ a: MixedPick.EdgeItem, _ b: MixedPick.EdgeItem) -> Bool {
        a.bodyID == b.bodyID && MixedPick.overlaps(a.edges, b.edges)
    }

    private static func normalizedIfNonZero(_ v: SIMD3<Double>) -> SIMD3<Double> {
        let len = simd_length(v)
        return len > 1e-12 ? v / len : v
    }

    private static func defaultEdgeSource(for edge: MixedPick.EdgeItem) -> ConstructionSource {
        let points = edge.edges.flatMap { [SIMD3<Double>($0.start), SIMD3<Double>($0.end)] }
        return .bodyEdge(edge.bodyID, points: points, meshRevision: edge.meshRevision)
    }
}
