//
//  EditorViewModel+TouchSearch.swift
//  modlr3d
//
//  Which bodies a profile tool's Done touches (Extrude, Revolve, Sweep,
//  Loft), looked for off the main actor: the kernel first (distance, common,
//  cut), a mesh intersection only when it can't answer. Against a coil one
//  mesh intersection takes seconds, so the search runs under the
//  "Computing…" panel with its Cancel, and the commit lands afterwards.
//

import Foundation
import os
import simd
import Euclid

/// A body a tool's commit will act on, its world mesh, and whether the tool
/// pushes into it (Extrude's sample point lies inside).
typealias TouchedBody = (target: Body, worldTarget: Euclid.Mesh, pushesIn: Bool)

/// The search behind a tool's Done: a pure value, run off the main actor.
nonisolated struct TouchSearch {
    /// Bodies near the tool, in the order the commit prefers them.
    var candidates: [Body]
    /// The body whose face the tool is on: always touched.
    var sourceID: BodyID?
    var override: BooleanOverride
    /// A point just inside the tool on its push side (Extrude); nil for tools
    /// with no push direction, which never subtract by themselves.
    var sample: Vector?
    /// Extrude's Intersect: the kernel's own test of one candidate. When every
    /// candidate is exact, the first it accepts is the only result.
    var keepsOneSolid: (@Sendable (Body) -> Bool)?
    /// The tool without its pad, when the one searched with has one (Extrude):
    /// past an end, the pad would turn an edge into a face. Built only when an
    /// explicit Union has to tell the two apart.
    var contactTool: (@Sendable () -> (brep: BRepHandle?, mesh: Euclid.Mesh))?

    func run(tool: BRepHandle?, toolMesh: Euclid.Mesh, token: CancelToken) -> [TouchedBody] {
        #if DEBUG
        EditorViewModel.TouchSearchDebug.record()
        if EditorViewModel.TouchSearchDebug.delay > 0 {
            Thread.sleep(forTimeInterval: EditorViewModel.TouchSearchDebug.delay)
        }
        #endif
        var meshes = [Euclid.Mesh?](repeating: nil, count: candidates.count)
        func worldMesh(_ i: Int) -> Euclid.Mesh {
            if let mesh = meshes[i] { return mesh }
            let target = candidates[i]
            let mesh = target.euclidMesh().transformed(by: target.transform.euclid)
            meshes[i] = mesh
            return mesh
        }

        if let keepsOneSolid, candidates.allSatisfy({ $0.brep != nil }) {
            for (i, target) in candidates.enumerated() where !token.isCancelled {
                if keepsOneSolid(target) { return [(target, worldMesh(i), false)] }
            }
            if token.isCancelled { return [] }
            // None built: the search below tells a miss from a kernel failure.
        }

        // Every body's push-in first: under Auto one body pushed into makes
        // the whole commit a cut, and a cut takes every body it touches.
        // A body whose bounds miss the sample can't contain it, so its mesh
        // is never made for this.
        var pushesIn = [Bool](repeating: false, count: candidates.count)
        if let sample {
            let pad = Vector(1e-3, 1e-3, 1e-3)
            for (i, target) in candidates.enumerated() where !token.isCancelled {
                let bounds = EditorViewModel.worldBounds(of: target)
                guard Euclid.Bounds(min: bounds.min - pad, max: bounds.max + pad)
                    .contains(Euclid.Bounds(min: sample, max: sample)) else { continue }
                pushesIn[i] = worldMesh(i).intersects(sample)
            }
        }
        let cuts = override == .subtract || (override == .auto && pushesIn.contains(true))

        lazy var contact = contactTool?() ?? (tool, toolMesh)
        var touched: [TouchedBody] = []
        for (i, target) in candidates.enumerated() where !token.isCancelled {
            guard pushesIn[i] || target.id == sourceID || Self.touches(
                target, worldTarget: { worldMesh(i) }, tool: tool, toolMesh: toolMesh,
                contactTool: override == .union ? { contact } : nil,
                isCancelled: { token.isCancelled }) else { continue }
            touched.append((target, worldMesh(i), pushesIn[i]))
            // Only a cut takes more than the first.
            if !cuts { break }
        }
        return token.isCancelled ? [] : touched
    }

    /// Whether the tool shares volume with `target` or, for an explicit Union
    /// (`contactTool`, the tool as it is, unpadded), at least shares a face
    /// with it. The kernel answers when both are exact; the mesh
    /// intersection, slow against a coil, only when it can't.
    ///
    /// "Touch" needs real overlap volume: a body merely flush against the
    /// tool (a shared wall) intersects into zero-volume slivers and must stay
    /// untouched, or extrudes would grab bodies beside them. An explicit
    /// Union is the exception: a boss sketched on a face and extruded away
    /// from it meets the body only along that face, and "Union" is the person
    /// saying "join it anyway" (a stepped tower extruded off its base on Union
    /// once came back as a second body).
    static func touches(
        _ target: Body, worldTarget: () -> Euclid.Mesh, tool: BRepHandle?, toolMesh: Euclid.Mesh,
        contactTool: (() -> (brep: BRepHandle?, mesh: Euclid.Mesh))?,
        isCancelled: @escaping () -> Bool = { false }
    ) -> Bool {
        if let tool, let brep = target.brep,
           let world = OCCTKernel.transformed(brep, by: target.transform) {
            if let gap = OCCTKernel.minimumDistance(world, tool), gap > 1e-4 { return false }
            var shared: Double?
            if case let .success(outcome) = OCCTKernel.booleanResult(
                world, tool, op: OCCTKernel.booleanOp(.intersect)) {
                shared = OCCTKernel.volume(outcome.handle)
            } else if case let .success(outcome) = OCCTKernel.booleanResult(
                world, tool, op: OCCTKernel.booleanOp(.subtract)) {
                // No common solid: flush contact, or an intersection the kernel
                // got wrong. A cut tells which by what it takes off the body.
                shared = OCCTKernel.volume(world) - OCCTKernel.volume(outcome.handle)
            }
            if let shared {
                if shared > 1e-4 { return true }
                guard let contactTool else { return false }
                // Contact only: across a shared face the union is one solid
                // fewer; across a mere edge or corner, which must not join,
                // they stay apart. Not left to the meshes: a displayed mesh
                // is rounded, enough to open a gap or an overlap there.
                if let contact = contactTool().brep, case let .success(outcome) = OCCTKernel.booleanResult(
                    world, contact, op: OCCTKernel.booleanOp(.union)) {
                    return outcome.solidCount
                        < OCCTKernel.solidCount(world) + OCCTKernel.solidCount(contact)
                }
            }
        }
        // A cancelled kernel fails every op above: not a reason for the meshes.
        guard !isCancelled() else { return false }
        #if DEBUG
        EditorViewModel.TouchSearchDebug.recordMeshFallback()
        #endif
        let overlap = worldTarget().intersection(toolMesh, isCancelled: isCancelled)
        if KernelOps.volume(of: overlap) > 1e-4 { return true }
        guard let contactTool, !overlap.polygons.isEmpty else { return false }
        return !worldTarget().intersection(contactTool().mesh, isCancelled: isCancelled).polygons.isEmpty
    }
}

extension EditorViewModel {
    #if DEBUG
    /// Test hook: touch searches run (all, on the main thread), mesh
    /// intersections they fell back to, searches whose Done has come back
    /// (cancelled or not), and an artificial delay at the start of each.
    nonisolated enum TouchSearchDebug {
        private static let state = OSAllocatedUnfairLock(initialState: (all: 0, main: 0))
        private static let fallbacks = OSAllocatedUnfairLock(initialState: 0)
        static var counts: (all: Int, main: Int) { state.withLock { $0 } }
        static var meshFallbacks: Int { fallbacks.withLock { $0 } }
        /// Done's searches for touched bodies that have ended, cancelled or not.
        nonisolated(unsafe) static var searchesEnded = 0
        nonisolated(unsafe) static var delay: Double = 0
        static func record() {
            let onMain = Thread.isMainThread
            state.withLock { $0.all += 1; if onMain { $0.main += 1 } }
        }
        static func recordMeshFallback() { fallbacks.withLock { $0 += 1 } }
        static func reset() {
            state.withLock { $0 = (0, 0) }
            fallbacks.withLock { $0 = 0 }
            searchesEnded = 0
            delay = 0
        }
    }
    #endif

    /// Build the tool and search for the bodies it touches off the main
    /// actor, under `token`; then `land` on the main actor with the tool's
    /// mesh and what was found. The landing checks the token and whether the
    /// tool is still the one that asked.
    func launchTouchSearch(
        _ search: TouchSearch, token: CancelToken,
        buildTool: @escaping @Sendable () -> (brep: BRepHandle?, mesh: Euclid.Mesh),
        land: @escaping @MainActor (Euclid.Mesh, [TouchedBody]) -> Void
    ) {
        Task {
            let (mesh, touched) = await Task.detached(priority: .userInitiated) {
                OCCTKernel.withCancelToken(token.occtToken) { () -> (Euclid.Mesh, [TouchedBody]) in
                    let tool = buildTool()
                    return (tool.mesh, search.run(tool: tool.brep, toolMesh: tool.mesh, token: token))
                }
            }.value
            #if DEBUG
            defer { TouchSearchDebug.searchesEnded += 1 }
            #endif
            land(mesh, touched)
        }
    }

    /// Done for Extrude, Sweep and Loft: a new body, or a boolean with the
    /// bodies the tool really meets, found off the main actor (see
    /// `TouchSearch`). With no body near on Auto it commits at once.
    func commitFindingTouched(
        preview: Body, sample: Vector?, title: String, context: ToolContext,
        keepsOneSolid: (@Sendable (Body) -> Bool)? = nil,
        contactTool: (@Sendable () -> (brep: BRepHandle?, mesh: Euclid.Mesh))? = nil,
        tool: @escaping @Sendable () -> (brep: BRepHandle?, mesh: Euclid.Mesh)
    ) {
        // A commit whose replay is still queued or in flight owns the tool
        // until its `then` lands; a second commit meanwhile is ignored.
        guard !(toolCommitOutstanding && session.isRebuildPending) else { return }
        let override = context.booleanOverride
        if override == .newBody {
            addStandaloneToolBody(preview: preview, title: title, context: context)
            return
        }
        // The slack only decides whether to search, so it is generous: the
        // preview mesh cuts corners on curves, and an exact loft through three
        // or more sections is smooth and can bulge well past its mesh.
        let bounds = Self.worldBounds(of: preview)
        let size = bounds.size
        let side = max(size.x, size.y, size.z)
        let bulges = context.loftProfiles.count >= 3 && {
            if case .loft = context.kind { return true }
            return false
        }()
        let slack = bulges ? side : 0.05 + 0.02 * side
        let pad = Vector(slack, slack, slack)
        let gate = Euclid.Bounds(min: bounds.min - pad, max: bounds.max + pad)
        let candidates = booleanCandidates(for: context).filter {
            context.sourceBody == $0.id || gate.intersects(Self.worldBounds(of: $0))
        }
        if override == .auto && candidates.isEmpty {
            addStandaloneToolBody(preview: preview, title: title, context: context)
            return
        }
        let search = TouchSearch(
            candidates: candidates, sourceID: context.sourceBody, override: override,
            sample: sample, keepsOneSolid: keepsOneSolid, contactTool: contactTool)
        let token = facePreviewSession.beginDetachedCommit()
        let dispatchedChangeCount = session.changeCount
        launchTouchSearch(search, token: token, buildTool: tool) { [weak self] mesh, touched in
            guard let self, self.facePreviewSession.finishDetachedCommit(token) else { return }
            guard let current = self.toolContext, current.instance == context.instance,
                  current.booleanOverride == override, current.symmetric == context.symmetric,
                  current.previewRevision == context.previewRevision, current.preview != nil,
                  self.session.changeCount == dispatchedChangeCount else { return }
            self.commitToolResult(preview: preview, mergeTool: mesh, title: title,
                                  context: current, touched: touched)
        }
    }

    /// Extrude's Done (a sketch profile, or a face's own prism): the tool
    /// searched with is the padded prism `KernelOps.overlapExtrudeTool`
    /// makes, as a mesh and, when the kernel owns the op, as a solid over the
    /// same extent. A sketch on a body's face pulled away meets the body only
    /// through that pad, which is why Auto joins it. Whether an explicit Union
    /// has a shared face is asked of the prism without the pad.
    func commitExtrudeFindingTouched(preview: Body, sample: Vector?, context: ToolContext,
                                     distance: Double) {
        let outer = context.profile, holes = context.holes, plane = context.plane
        let extras = context.extraProfiles.map { (profile: $0.profile, holes: $0.holes) }
        let symmetric = context.symmetric
        let exact = OCCTKernel.useOCCTAsSourceOfTruth
        var keepsOneSolid: (@Sendable (Body) -> Bool)?
        if exact, context.booleanOverride == .intersect {
            keepsOneSolid = { target in
                if case .cut = ExtrudeCutKit.cut(
                    target, outer: outer, holes: holes, extras: extras, plane: plane,
                    distance: distance, symmetric: symmetric, kind: .intersect) {
                    return true
                }
                return false
            }
        }
        @Sendable func prism(pad: Double) -> (brep: BRepHandle?, mesh: Euclid.Mesh) {
            let mesh = KernelOps.overlapExtrudeTool(
                profile: outer, holes: holes, extraProfiles: extras, in: plane,
                distance: distance, symmetric: symmetric, pad: pad)
            guard exact else { return (nil, mesh) }
            let z = KernelOps.overlapExtrudeRange(distance: distance, symmetric: symmetric, pad: pad)
            let brep = OCCTKernel.extrudeSolid(
                outer: outer, holes: holes, extras: extras, zMin: z.zMin, zMax: z.zMax,
                origin: plane.origin, xAxis: plane.xAxis, yAxis: plane.yAxis, normal: plane.normal)
            return (brep, mesh)
        }
        commitFindingTouched(
            preview: preview, sample: sample, title: L("Extrude"), context: context,
            keepsOneSolid: keepsOneSolid, contactTool: { prism(pad: 0) }
        ) { prism(pad: 0.001) }
    }
}
