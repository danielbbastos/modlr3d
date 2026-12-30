//
//  MirrorToolState.swift
//  modlr3d
//
//  Pure-value state for the interactive Mirror tool: targets (bodies, sketch
//  shapes, or a construction plane), the mirror plane, keep-original toggle,
//  pick mode, and status/instruction text. Testable without an editor.
//

import Foundation
import simd

nonisolated struct MirrorToolState: Equatable, Sendable {
    enum PickMode: Equatable, Sendable {
        /// Tapping bodies toggles them in/out of `bodies`.
        case targets
        /// Tapping a plane tile, construction plane, or planar face sets `mirrorPlane`.
        case plane
    }

    enum MirrorPlaneSource: Equatable, Sendable {
        case worldPlane
        case constructionPlane(ConstructionPlaneID)
        case bodyFace(BodyID)
    }

    struct SketchTarget: Equatable, Sendable {
        var sketchID: SketchID
        var entityIDs: Set<UUID>
    }

    /// Bodies to mirror, in pick order (deduplicated).
    var bodies: [BodyID] = []
    /// Sketch shapes to mirror in the model view (when not mirroring bodies).
    var sketchTarget: SketchTarget?
    /// Construction planes to mirror, in pick order (deduplicated).
    var planeTargets: [ConstructionPlaneID] = []
    /// Active mirror plane.
    var mirrorPlane: SketchPlane?
    /// Origin of the active mirror plane, used to convert a face or
    /// construction plane into a mirror target when its badge is tapped.
    var mirrorPlaneSource: MirrorPlaneSource?
    /// Explicit quad side length for finite plane sources (body faces and
    /// construction planes).
    var mirrorPlaneDisplaySize: Double?
    /// Exact 3D world point where the user touched the mirror plane or face,
    /// used to anchor the mirror-plane badge.
    var mirrorPlaneAnchor: SIMD3<Double>?
    /// Human-readable label for `mirrorPlane` (e.g. "XY Plane", "Plane 1", "Face").
    var mirrorPlaneLabel: String?
    /// When true, originals stay alongside the mirrored copies.
    var keepOriginal = true
    /// Current viewport tap routing mode.
    var pickMode: PickMode = .targets
    /// Non-nil when the current combination fails to mirror.
    var failureMessage: String?

    init(
        bodies: [BodyID] = [],
        sketchTarget: SketchTarget? = nil,
        planeTargets: [ConstructionPlaneID] = [],
        mirrorPlane: SketchPlane? = nil,
        mirrorPlaneSource: MirrorPlaneSource? = nil,
        mirrorPlaneDisplaySize: Double? = nil,
        mirrorPlaneAnchor: SIMD3<Double>? = nil,
        mirrorPlaneLabel: String? = nil,
        keepOriginal: Bool = true,
        pickMode: PickMode? = nil,
        failureMessage: String? = nil
    ) {
        var seenBodies = Set<BodyID>()
        self.bodies = bodies.filter { seenBodies.insert($0).inserted }
        self.sketchTarget = sketchTarget
        var seenPlanes = Set<ConstructionPlaneID>()
        self.planeTargets = planeTargets.filter { seenPlanes.insert($0).inserted }
        self.mirrorPlane = mirrorPlane
        self.mirrorPlaneSource = mirrorPlaneSource
        self.mirrorPlaneDisplaySize = mirrorPlaneDisplaySize
        self.mirrorPlaneAnchor = mirrorPlaneAnchor
        self.mirrorPlaneLabel = mirrorPlaneLabel
        self.keepOriginal = keepOriginal
        self.failureMessage = failureMessage
        if let pickMode {
            self.pickMode = pickMode
        } else {
            self.pickMode = (self.bodies.isEmpty && sketchTarget == nil && self.planeTargets.isEmpty)
                ? .targets : .plane
        }
    }

    var hasTargets: Bool {
        !bodies.isEmpty || sketchTarget != nil || !planeTargets.isEmpty
    }

    var canApply: Bool {
        hasTargets && mirrorPlane != nil && failureMessage == nil
    }

    var canConvertMirrorPlaneToTarget: Bool {
        switch mirrorPlaneSource {
        case .bodyFace(let id):
            return !bodies.contains(id)
        case .constructionPlane(let id):
            return !planeTargets.contains(id)
        case .worldPlane, nil:
            return false
        }
    }

    mutating func addBody(_ id: BodyID) {
        if !bodies.contains(id) {
            bodies.append(id)
        }
        sketchTarget = nil
        failureMessage = nil
    }

    mutating func tapBody(_ id: BodyID) {
        if let index = bodies.firstIndex(of: id) {
            bodies.remove(at: index)
        } else {
            bodies.append(id)
        }
        sketchTarget = nil
        failureMessage = nil
    }

    mutating func removeBody(_ id: BodyID) {
        bodies.removeAll { $0 == id }
        failureMessage = nil
    }

    mutating func addPlaneTarget(_ id: ConstructionPlaneID) {
        if !planeTargets.contains(id) {
            planeTargets.append(id)
        }
        sketchTarget = nil
        failureMessage = nil
    }

    mutating func removePlaneTarget(_ id: ConstructionPlaneID) {
        planeTargets.removeAll { $0 == id }
        failureMessage = nil
    }

    mutating func setPlane(
        _ plane: SketchPlane,
        label: String,
        source: MirrorPlaneSource = .worldPlane,
        displaySize: Double? = nil,
        anchor: SIMD3<Double>? = nil
    ) {
        mirrorPlane = plane
        mirrorPlaneLabel = label
        mirrorPlaneSource = source
        mirrorPlaneDisplaySize = displaySize
        mirrorPlaneAnchor = anchor
        failureMessage = nil
    }

    mutating func clearPlane() {
        mirrorPlane = nil
        mirrorPlaneLabel = nil
        mirrorPlaneSource = nil
        mirrorPlaneDisplaySize = nil
        mirrorPlaneAnchor = nil
        failureMessage = nil
        pickMode = .plane
    }

    /// Taps the mirror-plane badge: clears the active mirror plane and, when
    /// it came from a body face or construction plane not already targeted,
    /// converts that item into a mirror target.
    mutating func cycleMirrorPlaneBadge() {
        let source = mirrorPlaneSource
        mirrorPlane = nil
        mirrorPlaneLabel = nil
        mirrorPlaneSource = nil
        mirrorPlaneDisplaySize = nil
        mirrorPlaneAnchor = nil
        failureMessage = nil
        switch source {
        case .bodyFace(let bodyID):
            if !bodies.contains(bodyID) {
                addBody(bodyID)
            }
        case .constructionPlane(let planeID):
            if !planeTargets.contains(planeID) {
                addPlaneTarget(planeID)
            }
        case .worldPlane, nil:
            break
        }
        pickMode = hasTargets ? .plane : .targets
    }

    func pruned(
        keeping available: Set<BodyID>,
        planes availablePlanes: Set<ConstructionPlaneID>? = nil
    ) -> MirrorToolState {
        var copy = self
        copy.bodies = bodies.filter(available.contains)
        if let availablePlanes {
            copy.planeTargets = planeTargets.filter(availablePlanes.contains)
        }
        return copy
    }
}

nonisolated enum MirrorToolText {
    static var title: String { L("Mirror") }

    static func status(state: MirrorToolState) -> BodyToolText.Status? {
        if let failure = state.failureMessage, !failure.isEmpty {
            return BodyToolText.Status(text: failure, isFailure: true)
        }
        let bodiesPart: String? = state.bodies.isEmpty ? nil : {
            let count = state.bodies.count
            return LCount(count, one: "\(count) body", other: "\(count) bodies")
        }()
        let planesPart: String? = state.planeTargets.isEmpty ? nil : {
            let count = state.planeTargets.count
            return LCount(count, one: "\(count) plane", other: "\(count) planes")
        }()
        if let bodiesPart, let planesPart {
            return BodyToolText.Status(text: "\(bodiesPart), \(planesPart)", isFailure: false)
        }
        if let bodiesPart {
            return BodyToolText.Status(text: bodiesPart, isFailure: false)
        }
        if let planesPart {
            return BodyToolText.Status(text: planesPart, isFailure: false)
        }
        return nil
    }

    static func instruction(state: MirrorToolState) -> String {
        if !state.hasTargets {
            return L("Tap bodies to mirror")
        }
        if state.mirrorPlane == nil {
            return L("Tap a face or plane as the mirror plane")
        }
        return L("Tap Apply to mirror, or pick another plane")
    }
}
