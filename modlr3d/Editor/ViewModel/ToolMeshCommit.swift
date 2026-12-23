//
//  ToolMeshCommit.swift
//  modlr3d
//
//  The mesh path of a profile tool's Done (Extrude, Revolve, Sweep, Loft):
//  the boolean on each target body, when the replay can't own the commit.
//  Against a coil one mesh boolean takes seconds, so it runs off the main
//  actor in the rebuild queue's turn (`DocumentSession.enqueueWork`), under
//  the "Computing…" card and its Cancel.
//

import Foundation
import os
import simd
import Euclid

/// Every target's result as a pure value, run off the main actor.
nonisolated struct ToolMeshCommit {
    typealias Extrude = (outer: Profile, holes: [Profile], extras: [(profile: Profile, holes: [Profile])],
                         plane: SketchPlane, distance: Double, symmetric: Bool)

    /// Each target as it is live, and its world mesh when the search's is
    /// still current (nil: made from `live`).
    var targets: [(live: Body, worldTarget: Euclid.Mesh?)]
    var mergeTool: Euclid.Mesh
    var kind: BooleanKind
    /// An Extrude's prism: an analytic target is cut by the kernel instead.
    var extrude: Extrude?

    enum Outcome {
        /// One result per target, in order, named and revised by the landing.
        case replaced([Body])
        /// Nothing changes; `closesTool` when there is nothing left to retry.
        case refused(String, closesTool: Bool)
        /// Stopped: a partial mesh or a stopped kernel op, never a result.
        case cancelled
    }

    func run(token: CancelToken) -> Outcome {
        #if DEBUG
        EditorViewModel.MeshCommitDebug.record()
        defer { EditorViewModel.MeshCommitDebug.recordEnd() }
        let wake = Date().addingTimeInterval(EditorViewModel.MeshCommitDebug.delay)
        while Date() < wake, !token.isCancelled { Thread.sleep(forTimeInterval: 0.01) }
        #endif
        var results: [Body] = []
        for (live, searched) in targets {
            if token.isCancelled { return .cancelled }
            let worldTarget = searched ?? live.euclidMesh().transformed(by: live.transform.euclid)
            // Every kind, not just a cut: a union through the mesh below
            // drops an analytic target (an imported part) to facets for good.
            if let extrude {
                let outcome = ExtrudeCutKit.cut(
                    live, outer: extrude.outer, holes: extrude.holes, extras: extrude.extras,
                    plane: extrude.plane, distance: extrude.distance, symmetric: extrude.symmetric,
                    kind: kind)
                // A stopped kernel op looks like a failure.
                if token.isCancelled { return .cancelled }
                switch outcome {
                case .cut(let after):
                    results.append(after)
                    continue
                case .failed(let message):
                    return .refused(message, closesTool: false) // the tool stays up
                case .declined:
                    break // a mesh body: cut as a mesh, below
                }
            }
            let merged: Euclid.Mesh
            switch kind {
            case .union:
                merged = worldTarget.union(mergeTool, isCancelled: { token.isCancelled }).makeWatertight()
            case .subtract:
                merged = worldTarget.subtracting(mergeTool, isCancelled: { token.isCancelled }).makeWatertight()
            case .intersect:
                merged = worldTarget.intersection(mergeTool, isCancelled: { token.isCancelled }).makeWatertight()
            }
            // A stopped boolean returns a partial mesh.
            if token.isCancelled { return .cancelled }
            guard !merged.polygons.isEmpty else {
                return .refused(kind == .intersect
                    ? L("The intersection is empty — the bodies don't overlap.")
                    : L("The cut removed the entire body."), closesTool: true)
            }
            guard !MeshSeamKit.boolean(merged, opened: worldTarget) else {
                return .refused(MeshSeamKit.refusalMessage(for: live.name), closesTool: false) // the tool stays up
            }

            // Preserve the pivot; rotation/scale bake into the mesh.
            let pivot = live.transform.translation
            var transform = Transform3D.identity
            transform.translation = pivot
            let localMesh = merged.translated(by: Vector(-pivot.x, -pivot.y, -pivot.z))
            results.append(Body(
                id: live.id,
                name: live.name,
                transform: transform,
                primitive: nil,
                euclidMesh: localMesh,
                revision: 0 // assigned by the command
            ))
        }
        return .replaced(results)
    }
}

extension EditorViewModel {
    #if DEBUG
    /// Test hook: mesh commits run (all, on the main thread), how many have
    /// ended (cancelled or not), and an artificial delay at the start of each
    /// that a Cancel cuts short.
    nonisolated enum MeshCommitDebug {
        private static let state = OSAllocatedUnfairLock(initialState: (all: 0, main: 0, ended: 0))
        static var counts: (all: Int, main: Int) { state.withLock { ($0.all, $0.main) } }
        static var ended: Int { state.withLock { $0.ended } }
        nonisolated(unsafe) static var delay: Double = 0
        static func record() {
            let onMain = Thread.isMainThread
            state.withLock { $0.all += 1; if onMain { $0.main += 1 } }
        }
        static func recordEnd() { state.withLock { $0.ended += 1 } }
        static func reset() {
            state.withLock { $0 = (0, 0, 0) }
            delay = 0
        }
    }
    #endif
}
