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

    struct SketchTarget: Equatable, Sendable {
        var sketchID: SketchID
        var entityIDs: Set<UUID>
    }

    /// Bodies to mirror, in pick order (deduplicated).
    var bodies: [BodyID] = []
    /// Sketch shapes to mirror in the model view (when not mirroring bodies).
    var sketchTarget: SketchTarget?
    /// Construction plane to mirror (when not mirroring bodies or sketch shapes).
    var planeTargetID: ConstructionPlaneID?
    /// Active mirror plane.
    var mirrorPlane: SketchPlane?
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
        planeTargetID: ConstructionPlaneID? = nil,
        mirrorPlane: SketchPlane? = nil,
        mirrorPlaneLabel: String? = nil,
        keepOriginal: Bool = true,
        pickMode: PickMode? = nil,
        failureMessage: String? = nil
    ) {
        var seen = Set<BodyID>()
        self.bodies = bodies.filter { seen.insert($0).inserted }
        self.sketchTarget = sketchTarget
        self.planeTargetID = planeTargetID
        self.mirrorPlane = mirrorPlane
        self.mirrorPlaneLabel = mirrorPlaneLabel
        self.keepOriginal = keepOriginal
        self.failureMessage = failureMessage
        if let pickMode {
            self.pickMode = pickMode
        } else {
            self.pickMode = (self.bodies.isEmpty && sketchTarget == nil && planeTargetID == nil)
                ? .targets : .plane
        }
    }

    var hasTargets: Bool {
        !bodies.isEmpty || sketchTarget != nil || planeTargetID != nil
    }

    var canApply: Bool {
        hasTargets && mirrorPlane != nil && failureMessage == nil
    }

    mutating func tapBody(_ id: BodyID) {
        if let index = bodies.firstIndex(of: id) {
            bodies.remove(at: index)
        } else {
            bodies.append(id)
        }
        sketchTarget = nil
        planeTargetID = nil
        failureMessage = nil
    }

    mutating func removeBody(_ id: BodyID) {
        bodies.removeAll { $0 == id }
        failureMessage = nil
    }

    mutating func setPlane(_ plane: SketchPlane, label: String) {
        mirrorPlane = plane
        mirrorPlaneLabel = label
        failureMessage = nil
    }

    mutating func clearPlane() {
        mirrorPlane = nil
        mirrorPlaneLabel = nil
        failureMessage = nil
        pickMode = .plane
    }

    func pruned(keeping available: Set<BodyID>) -> MirrorToolState {
        var copy = self
        copy.bodies = bodies.filter(available.contains)
        return copy
    }
}

nonisolated enum MirrorToolText {
    static var title: String { L("Mirror") }

    static func status(state: MirrorToolState) -> BodyToolText.Status? {
        if let failure = state.failureMessage, !failure.isEmpty {
            return BodyToolText.Status(text: failure, isFailure: true)
        }
        if !state.bodies.isEmpty {
            let count = state.bodies.count
            return BodyToolText.Status(
                text: LCount(count, one: "\(count) body", other: "\(count) bodies"),
                isFailure: false
            )
        }
        if state.planeTargetID != nil {
            return BodyToolText.Status(text: L("1 plane"), isFailure: false)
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
