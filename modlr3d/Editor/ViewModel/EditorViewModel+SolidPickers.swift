//
//  EditorViewModel+SolidPickers.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Revolve axis, sweep path, loft, helix, tool drag.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// "Revolve" in the extrude bar: the next tap must land on a sketch line,
    /// which becomes the axis of revolution.
    func beginRevolveAxisPick() {
        guard case .extruding = mode, let context = toolContext,
              context.sketchID != nil
        else { return }
        // A Done still looking for touched bodies belongs to the tool as it was.
        abandonFaceCommit()
        resetExtrudeEntryClaim()
        mode = .pickingRevolveAxis
    }

    func cancelRevolveAxisPick() {
        if case .pickingRevolveAxis = mode {
            resetExtrudeEntryClaim()
            mode = .extruding
        }
    }

    /// A tap while picking the axis (`RevolveAxisPicker`): the best line
    /// under the tap that lies in the sketch plane becomes the axis. Lines
    /// hit only outside the plane get a reason; a miss does nothing; a
    /// profile that crosses the picked axis keeps the pick open.
    func pickRevolveAxis(ray: Ray) {
        guard let context = toolContext,
              let sketchID = context.sketchID,
              let sketch = session.document.sketches.first(where: { $0.id == sketchID })
        else {
            cancelTool()
            return
        }
        let plane = context.plane
        var candidates: [RevolveAxisPicker.Candidate] = []
        for axis in session.document.axes where !axis.isHidden {
            let (start, end) = axis.endpoints
            candidates.append(.init(kind: .constructionAxis, start: start, end: end, label: axis.name))
        }
        for entity in sketch.entities {
            let construction = sketch.isConstruction(entity.id)
            for (a, b) in RevolveAxisPicker.straightSides(of: entity) {
                candidates.append(.init(
                    kind: construction ? .constructionLine : .sketchLine,
                    start: sketch.plane.toWorld(a), end: sketch.plane.toWorld(b),
                    label: construction ? L("Construction line") : L("Sketch line")))
            }
        }
        for body in session.document.bodies where !body.isHidden {
            for edge in RevolveAxisPicker.straightEdges(
                kernelSegments: body.render.kernelEdgeSegments, kernelIDs: body.render.kernelEdgeIDs,
                meshSegments: body.edges.segments, transform: body.transform.matrixFloat) {
                candidates.append(.init(kind: .bodyEdge, start: edge.0, end: edge.1, label: L("Edge")))
            }
        }
        candidates += RevolveAxisPicker.worldAxes.map { axis in
            var named = axis
            named.label = L("\(axis.label) axis")
            return named
        }
        // Body edges behind a nearer surface of the document can't be hit
        // (the tool's own preview is not in the way).
        let occluders = ViewportScene(bodies: scene.bodies.filter { $0.id != toolPreviewID })
        let depth = HitTester.pickBody(ray: ray, in: occluders).map { Double($0.distance) }
        let tolerance = SketchHitTester.screenPickTolerance(worldUnitsPerPoint: worldPerPoint)
        switch RevolveAxisPicker.pick(
            rayOrigin: SIMD3<Double>(ray.origin), rayDirection: SIMD3<Double>(ray.direction),
            candidates: candidates, plane: plane, tolerance: tolerance, occlusionDepth: depth) {
        case .miss:
            return
        case .notInPlane:
            showNotice(L("That axis isn't in the sketch's plane."))
        case .picked(let candidate):
            applyRevolveAxis(RevolveAxisPicker.axis(of: candidate, in: plane),
                             label: candidate.label, context: context)
        }
    }

    /// Commit a chosen revolve axis into the live tool context at a full
    /// turn, or report the one failure and stay in the pick.
    func applyRevolveAxis(_ axis: RevolveAxis, label: String? = nil, context: ToolContext) {
        guard ApproximateRevolve.plan(profile: context.profile, holes: context.holes,
                                      plane: context.plane, axis: axis) != nil else {
            // Profile crosses (or collapses onto) the axis.
            showNotice(L("The profile crosses the axis line. Pick a line beside the profile."))
            return
        }
        // A new axis starts again: no job, mesh or result of the old one.
        resetRevolveState()
        var candidate = context
        candidate.kind = .revolve(axis: axis, angle: 360, elevation: 0)
        rebuildToolPreview(&candidate)
        revolveAxisLabel = label
        toolContext = candidate
        mode = .extruding
    }

    static func distanceToSegment(
        _ p: SIMD2<Double>, a: SIMD2<Double>, b: SIMD2<Double>
    ) -> Double {
        let ab = b - a
        let lengthSquared = simd_length_squared(ab)
        guard lengthSquared > 1e-18 else { return simd_length(p - a) }
        let t = min(max(simd_dot(p - a, ab) / lengthSquared, 0), 1)
        return simd_length(p - (a + ab * t))
    }

    /// "Sweep" in the extrude bar: subsequent taps on open sketch entities
    /// (lines/arcs, any visible sketch) chain into the sweep spine.
    func beginSweepPathPick() {
        guard case .extruding = mode, let context = toolContext,
              context.sketchID != nil
        else { return }
        // A Done still looking for touched bodies belongs to the tool as it was.
        abandonFaceCommit()
        resetExtrudeEntryClaim()
        mode = .pickingSweepPath
    }

    /// Cancel returns to the plain extrude tool (like the revolve axis pick).
    func cancelSweepPathPick() {
        guard case .pickingSweepPath = mode else { return }
        resetExtrudeEntryClaim()
        guard var context = toolContext else {
            mode = .idle
            return
        }
        context.kind = .extrude(distance: 2)
        context.sweepPathEntityIDs = []
        rebuildToolPreview(&context)
        toolContext = context
        mode = .extruding
    }

    /// Tap while picking the sweep path: the nearest open entity chains onto
    /// the spine; tapping empty space commits a nonempty path (extrude's rule).
    func pickSweepPathEntity(ray: Ray) {
        // A Done is looking for touched bodies: the path is fixed meanwhile.
        guard !isComputingFaceCommit else { return }
        guard var context = toolContext else {
            cancelTool()
            return
        }
        let tolerance = SketchHitTester.screenPickTolerance(worldUnitsPerPoint: worldPerPoint)
        var best: (entity: SketchEntity, plane: SketchPlane, distance: Double)?
        for sketch in session.document.sketches where !sketch.isHidden {
            guard let local = localPoint(of: ray, on: sketch.plane) else { continue }
            for entity in sketch.entities {
                guard let points = Self.sweepPathPolyline(of: entity) else { continue }
                var distance = Double.infinity
                for i in 1..<points.count {
                    distance = min(
                        distance,
                        Self.distanceToSegment(local, a: points[i - 1], b: points[i])
                    )
                }
                if distance <= tolerance, best == nil || distance < best!.distance {
                    best = (entity, sketch.plane, distance)
                }
            }
        }
        guard let hit = best else {
            if case .sweep = context.kind { commitTool() }
            return
        }
        guard !context.sweepPathEntityIDs.contains(hit.entity.id),
              let localPolyline = Self.sweepPathPolyline(of: hit.entity)
        else { return }

        let segment = localPolyline.map { hit.plane.toWorld($0) }
        let spine: [SIMD3<Double>]
        if case .sweep(let existing, _) = context.kind, existing.count >= 2 {
            guard let joined = Self.chainedSpine(existing, adding: segment) else {
                errorMessage = L("That segment doesn't connect to the end of the path.")
                return
            }
            spine = joined
        } else {
            // First segment: start at the endpoint nearest the profile.
            let anchor = context.plane.toWorld(context.profile.centroid)
            spine = simd_length(segment.last! - anchor) < simd_length(segment.first! - anchor)
                ? segment.reversed()
                : segment
        }
        context.sweepPathEntityIDs.append(hit.entity.id)
        context.kind = .sweep(spine: spine)
        rebuildToolPreview(&context)
        toolContext = context
    }

    /// Plane-local polyline of an OPEN entity (lines/arcs); closed entities
    /// can't chain into a spine.
    nonisolated static func sweepPathPolyline(of entity: SketchEntity) -> [SIMD2<Double>]? {
        switch entity {
        case let .line(_, a, b):
            return [a, b]
        case let .arc(_, center, radius, startAngle, endAngle):
            let points = SketchEntity.arcPoints(
                center: center, radius: radius,
                startAngle: startAngle, endAngle: endAngle,
                segmentsPerTurn: SketchTessellator.circleSegments
            )
            return points.count >= 2 ? points : nil
        case let .spline(_, points, closed):
            // An open spline is a valid sweep spine — this is the main reason
            // to have splines at all (spec §4.11 sweeps along a drawn curve).
            guard !closed else { return nil }
            let curve = SketchEntity.splinePoints(points, closed: false)
            return curve.count >= 2 ? curve : nil
        case .rect, .circle, .ellipse, .polygon:
            return nil
        }
    }

    /// Append `segment` to `spine`, reversed so its nearer endpoint meets the
    /// spine's end; nil when neither endpoint is within `tolerance`. The
    /// junction point is dropped so tiny gaps close onto the spine end.
    nonisolated static func chainedSpine(
        _ spine: [SIMD3<Double>],
        adding segment: [SIMD3<Double>],
        tolerance: Double = 0.75
    ) -> [SIMD3<Double>]? {
        guard let end = spine.last, let first = segment.first, let last = segment.last
        else { return nil }
        let dFirst = simd_length(first - end)
        let dLast = simd_length(last - end)
        guard min(dFirst, dLast) <= tolerance else { return nil }
        let oriented: [SIMD3<Double>] = dLast < dFirst ? segment.reversed() : segment
        return spine + oriented.dropFirst()
    }

    /// Ray → plane-local point on an arbitrary plane.
    func localPoint(of ray: Ray, on plane: SketchPlane) -> SIMD2<Double>? {
        let planePoint = SIMD3<Float>(
            Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z)
        )
        let n = plane.normal
        let planeNormal = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
        guard let t = ray.intersect(planePoint: planePoint, planeNormal: planeNormal) else {
            return nil
        }
        let world = ray.point(at: t)
        return plane.toLocal(SIMD3(Double(world.x), Double(world.y), Double(world.z)))
    }

    func commitSweep(_ context: ToolContext, spine: [SIMD3<Double>]) {
        guard spine.count >= 2, let preview = context.preview else {
            cancelTool()
            return
        }
        // Like revolve: no push/pull direction — union overlapping bodies,
        // otherwise a new body.
        let helix: HelixSpec? = if case .sweep(_, let spec) = context.kind { spec } else { nil }
        let outer = context.profile, holes = context.holes, plane = context.plane
        let exact = OCCTKernel.useOCCTAsSourceOfTruth
        commitFindingTouched(preview: preview, sample: nil, title: L("Sweep"), context: context) {
            let brep = exact
                ? OCCTKernel.sweepSolid(outer: outer, holes: holes, plane: plane,
                                        spine: spine, helix: helix)
                : nil
            return (brep, preview.euclidMesh())
        }
    }

    /// "Loft" in the extrude bar: the armed profile becomes section 1; taps
    /// on more profile fills (any plane) append sections in tap order.
    func beginLoftProfilePick() {
        guard case .extruding = mode, var context = toolContext,
              let sketchID = context.sketchID
        else { return }
        // A Done still looking for touched bodies belongs to the tool as it was.
        abandonFaceCommit()
        resetExtrudeEntryClaim()
        context.loftProfiles = [(context.profile, context.holes, context.plane, sketchID)]
        context.kind = .loft
        rebuildToolPreview(&context)
        toolContext = context
        mode = .pickingLoftProfiles
    }

    /// Cancel returns to the plain extrude tool.
    func cancelLoftProfilePick() {
        guard case .pickingLoftProfiles = mode else { return }
        resetExtrudeEntryClaim()
        guard var context = toolContext else {
            mode = .idle
            return
        }
        context.kind = .extrude(distance: 2)
        context.loftProfiles = []
        rebuildToolPreview(&context)
        toolContext = context
        mode = .extruding
    }

    /// Back to the plain extrude on the same sketch profile: from a revolve
    /// axis / sweep path / loft pick, or from a Revolve, Sweep or Loft that
    /// is already built (its preview is dropped; nothing was committed, so
    /// there is no undo entry). The selection stays.
    func returnToProfileExtrude() {
        switch mode {
        case .pickingRevolveAxis: cancelRevolveAxisPick(); return
        case .pickingSweepPath: cancelSweepPathPick(); return
        case .pickingLoftProfiles: cancelLoftProfilePick(); return
        case .extruding: break
        default: return
        }
        guard var context = toolContext, context.sketchID != nil else { return }
        switch context.kind {
        case .revolve, .sweep, .loft: break
        default: return
        }
        resetExtrudeEntryClaim()
        context.kind = .extrude(distance: 2)
        context.sweepPathEntityIDs = []
        context.loftProfiles = []
        rebuildToolPreview(&context)
        toolContext = context
        mode = .extruding
    }

    /// Tap while picking loft sections: any profile fill appends a section.
    func pickLoftProfile(ray: Ray) {
        // A Done is looking for touched bodies: the sections are fixed meanwhile.
        guard !isComputingFaceCommit else { return }
        guard var context = toolContext, case .loft = context.kind else {
            cancelTool()
            return
        }
        guard let hit = profileHit(ray: ray) else { return }
        // The same fill can't be a section twice.
        guard !context.loftProfiles.contains(where: {
            $0.sketchID == hit.sketchID
                && $0.profile.sourceEntityIDs == hit.profile.sourceEntityIDs
        }) else { return }
        context.loftProfiles.append((hit.profile, hit.holes, hit.plane, hit.sketchID))
        rebuildToolPreview(&context)
        toolContext = context
    }

    func commitLoft(_ context: ToolContext) {
        guard context.loftProfiles.count >= 2 else {
            cancelTool()
            return
        }
        // Coplanar sections loft to a zero-thickness sheet — reject upfront
        // and keep the tool armed so another section can be added.
        let firstPlane = context.loftProfiles[0].plane
        guard context.loftProfiles.contains(where: {
            !$0.plane.isCoincident(with: firstPlane)
        }) else {
            errorMessage = L("Loft sections must lie on different planes — add a profile on another plane or face.")
            return
        }
        guard let preview = context.preview else {
            reportFailure(L("The loft produced no geometry."))
            cancelTool()
            return
        }
        // As `evalLoft`: a section with holes has no exact loft.
        let sections = context.loftProfiles.map { (profile: $0.profile, plane: $0.plane) }
        let exact = OCCTKernel.useOCCTAsSourceOfTruth
            && context.loftProfiles.allSatisfy { $0.holes.isEmpty }
        commitFindingTouched(preview: preview, sample: nil, title: L("Loft"), context: context) {
            (exact ? OCCTKernel.loftSolid(sections: sections) : nil, preview.euclidMesh())
        }
    }

    /// Axis candidates for a helical sweep in the active tool context:
    /// visible construction axes lying in the sketch plane, then sketch lines
    /// (construction lines first).
    struct HelixAxisOption: Identifiable, Hashable, Sendable {
        let id: String
        let label: String
        let axis: RevolveAxis
    }

    var availableHelixAxes: [HelixAxisOption] {
        guard let context = toolContext else { return [] }
        let plane = context.plane
        let tolerance = SnapEngine.pointTolerance * 2
        var options: [HelixAxisOption] = []
        for axis in session.document.axes where !axis.isHidden {
            let (start, end) = axis.endpoints
            guard abs(simd_dot(start - plane.origin, plane.normal)) <= tolerance,
                  abs(simd_dot(end - plane.origin, plane.normal)) <= tolerance
            else { continue }
            let a = plane.toLocal(start)
            let b = plane.toLocal(end)
            guard simd_length(b - a) > 1e-9 else { continue }
            options.append(HelixAxisOption(
                id: "axis-\(axis.id.raw.uuidString)",
                label: axis.name,
                axis: RevolveAxis(point: a, direction: b - a)
            ))
        }
        if let sketchID = context.sketchID,
           let sketch = session.document.sketches.first(where: { $0.id == sketchID }) {
            var constructionCount = 0
            var lineCount = 0
            var constructionOptions: [HelixAxisOption] = []
            var regularOptions: [HelixAxisOption] = []
            for entity in sketch.entities {
                guard case let .line(id, a, b) = entity, simd_length(b - a) > 1e-9 else { continue }
                if sketch.isConstruction(id) {
                    constructionCount += 1
                    constructionOptions.append(HelixAxisOption(
                        id: "line-\(id.uuidString)",
                        label: "\(L("Construction Line")) \(constructionCount)",
                        axis: RevolveAxis(point: a, direction: b - a)
                    ))
                } else {
                    lineCount += 1
                    regularOptions.append(HelixAxisOption(
                        id: "line-\(id.uuidString)",
                        label: "\(L("Line")) \(lineCount)",
                        axis: RevolveAxis(point: a, direction: b - a)
                    ))
                }
            }
            options += constructionOptions + regularOptions
        }
        return options
    }

    /// Build the exact `HelixSpec` for either a plane-normal helix (using the
    /// supplied `radius`) or an in-plane sketch axis (deriving the radius from
    /// the profile centroid's perpendicular distance to the axis line).
    nonisolated static func helixSpec(
        profileCentroid: SIMD2<Double>,
        in plane: SketchPlane,
        radius: Double,
        pitch: Double,
        turns: Double,
        leftHanded: Bool = false,
        axis: RevolveAxis? = nil
    ) -> HelixSpec? {
        guard turns > 1e-3, abs(pitch) > 1e-9 else { return nil }
        if let axis {
            let dirLen = simd_length(axis.direction)
            guard dirLen > 1e-9 else { return nil }
            let localDir = axis.direction / dirLen
            let centroidWorld = plane.toWorld(profileCentroid)
            let axisOriginWorld = plane.toWorld(axis.point)
            let axisDirWorld = simd_normalize(plane.xAxis * localDir.x + plane.yAxis * localDir.y)
            let offset = centroidWorld - axisOriginWorld
            let proj = simd_dot(offset, axisDirWorld) * axisDirWorld
            let radial = offset - proj
            let computedRadius = simd_length(radial)
            guard computedRadius > 1e-6 else { return nil }
            return HelixSpec(
                axisPoint: axisOriginWorld + proj,
                axisDirection: axisDirWorld,
                referenceDirection: radial / computedRadius,
                radius: computedRadius,
                pitch: pitch,
                turns: turns,
                startAngle: 0,
                leftHanded: leftHanded
            )
        }
        guard radius > 1e-6 else { return nil }
        let center = profileCentroid - SIMD2(radius, 0)
        return HelixSpec(
            axisPoint: plane.toWorld(center),
            axisDirection: simd_normalize(plane.normal),
            referenceDirection: simd_normalize(plane.xAxis),
            radius: radius,
            pitch: pitch,
            turns: turns,
            startAngle: 0,
            leftHanded: leftHanded
        )
    }

    /// "Helix" in the extrude bar: sweep the armed profile along a generated
    /// helical spine (coiling about `plane.normal` or an in-plane axis,
    /// starting at the profile centroid) and commit immediately.
    func commitHelixSweep(
        radius: Double,
        pitch: Double,
        turns: Double,
        leftHanded: Bool = false,
        axis: RevolveAxis? = nil
    ) {
        guard var context = toolContext, case .extrude = context.kind else { return }
        guard let spec = Self.helixSpec(
            profileCentroid: context.profile.centroid,
            in: context.plane,
            radius: radius,
            pitch: pitch,
            turns: turns,
            leftHanded: leftHanded,
            axis: axis
        ) else {
            errorMessage = axis != nil
                ? L("The profile lies on the selected axis. Pick an axis beside the profile.")
                : L("Helix needs a positive radius, pitch, and turns.")
            return
        }
        let spine = spec.sampledSpine(perTurn: 48)
        guard spine.count >= 2 else {
            errorMessage = L("The helix parameters produced no path.")
            return
        }
        context.kind = .sweep(spine: spine, helix: spec)
        context.sweepPathEntityIDs = []
        rebuildToolPreview(&context)
        guard context.preview != nil else {
            reportFailure(L("The helix sweep produced no geometry."))
            return
        }
        toolContext = context
        commitTool()
    }

    func beginToolDrag(ray: Ray) -> Bool {
        guard let context = toolContext, !isComputingFaceCommit else { return false }
        facePreviewSession.endSettlingDrag()
        // Start each drag with a clean cache so the first preview frame rebuilds
        // from the current source (not a body memoised during a prior commit).
        cachedPullWorldBody = nil
        isDraggingFace = context.isFaceOperation
        faceDragInBackground = context.isFaceOperation
        // A zero budget means no exact preview per tick at all.
        faceDragExactTooSlow = Self.exactFaceDragBudget <= 0
        faceDragShownExact = false
        // Only this drag's skipped frames count: a face tool cancelled while
        // its preview lagged must not make the next drag rebuild on release.
        facePreviewIsStale = false
        switch context.kind {
        case .extrude(let distance), .offsetPlane(let distance):
            let centroid = context.profile.centroid
            let world = context.plane.toWorld(centroid)
            let n = context.plane.normal
            let axisOrigin = SIMD3<Float>(Float(world.x), Float(world.y), Float(world.z))
            let axisDirection = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
            if abs(simd_dot(ray.direction, axisDirection)) < 0.95 {
                extrudeDragAnchor = LineMath.closestParamOnLine(
                    origin: axisOrigin, direction: axisDirection, to: ray
                )
            } else {
                extrudeDragAnchor = nil // head-on: screen-space fallback
            }
            toolDragStartValue = distance
        case .revolve:
            return false // the ring handle (`beginRevolveDrag`)
        case .sweep, .loft:
            return false // no drag-editable parameter
        }
        return true
    }

    /// `screenDeltaWorld`: cumulative drag distance since `.began` converted
    /// to world units by the viewport (positive = screen-up). Used when the
    /// camera looks straight down the pull axis, and to scrub revolve angles.
    func updateToolDrag(ray: Ray, screenDeltaWorld: Double) {
        guard let context = toolContext else { return }
        switch context.kind {
        case .extrude, .offsetPlane:
            let raw: Double
            if let anchor = extrudeDragAnchor {
                let centroid = context.profile.centroid
                let world = context.plane.toWorld(centroid)
                let n = context.plane.normal
                let axisOrigin = SIMD3<Float>(Float(world.x), Float(world.y), Float(world.z))
                let axisDirection = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
                guard let param = LineMath.closestParamOnLine(
                    origin: axisOrigin, direction: axisDirection, to: ray
                ) else { return }
                raw = toolDragStartValue + Double(param - anchor)
            } else {
                raw = toolDragStartValue + screenDeltaWorld
            }
            // Whole steps of the grid size.
            let value = gridSnappedLength(raw)
            if case .offsetPlane = context.kind {
                setOffsetPlaneDistance(value)
            } else {
                setExtrudeDistance(value)
            }
        case .revolve, .sweep, .loft:
            break // the ring drags a revolve; sweep and loft have no drag
        }
    }

    func endToolDrag() {
        // Releasing the drag keeps the dynamic preview so you can
        // refine the value; commit by tapping empty space or the tool button
        // ("select an empty area of the grid to complete the tool").
        settleAutoResultOnRelease()
        cancelApproxPauseTimer()
        approxFaceLoop = nil
        extrudeDragAnchor = nil
        cachedPullWorldBody = nil
        // Background face previews: the request in flight lands in the
        // background and the rest of the release follows it (`finishFaceDragSettle`).
        let wasBackground = faceDragInBackground
        faceDragInBackground = false
        if wasBackground, beginSettlingFaceDrag() { return }
        // The background preview, or a throttled mesh one, may lag the
        // finger: drop what is in flight and settle the value let go at on
        // the spot — still as a drag, so a refusal holds the last result.
        let behind = facePreviewJobs.isBehind || facePreviewIsStale
        settleFacePreviewJobs()
        if behind, var context = toolContext, context.isFaceOperation {
            rebuildToolPreview(&context)
            toolContext = context
        }
        isDraggingFace = false
        facePreviewIsStale = false
        // Let go past the limit (red arrow): back to the last distance that
        // built, which is what the part has been showing.
        if let context = toolContext, context.isFaceOperation, !context.isPendingValid,
           let last = context.lastBuiltDistance, case .extrude(let current) = context.kind,
           abs(current - last) > 1e-6 {
            setExtrudeDistance(last)
        }
    }

    /// The first arrow drag let go of: an Extrude still on Auto takes the
    /// Result Auto stands for at this distance, so the options show it
    /// (`BooleanOverride.autoResolved`). Once per tool; a Result the person
    /// picked is never replaced. Only where the concrete Result builds what
    /// Auto builds: a sketch profile, or a face's own prism (a mesh
    /// push/pull and Offset Face have no Boolean to show).
    func settleAutoResultOnRelease() {
        guard var context = toolContext, !context.resultSettled,
              case .extrude(let distance) = context.kind, abs(distance) > 1e-4 else { return }
        context.resultSettled = true
        guard context.booleanOverride == .auto else {
            toolContext = context
            return
        }
        let isFaceSource = context.sourceBody != nil
        if isFaceSource, !context.extrudesFacePrism || context.isOffsetFace {
            toolContext = context
            return
        }
        var pushesIn = false
        var touchesBody = false
        if !isFaceSource, let preview = context.preview {
            let toolBounds = Self.worldBounds(of: preview)
            let sign: Double = distance >= 0 ? 1 : -1
            let start = context.plane.toWorld(context.profile.centroid)
            let n = context.plane.normal
            // Just past the start (pushes in), just behind it (a sketch on a
            // body's face, pulled out of it) and just short of the far end
            // (reaches into a body). Bounds alone would count a body that
            // only shares a box with the tool, or sits flush against it.
            let ahead = start + n * sign * 0.01
            let behind = start - n * sign * 0.01
            let far = start + n * (distance - sign * 0.01)
            func inside(_ point: SIMD3<Double>, _ target: Body, _ bounds: Euclid.Bounds) -> Bool {
                bounds.intersects(Vector(point.x, point.y, point.z))
                    && ExtrudeEndKit.contains(point, body: target)
            }
            for target in booleanCandidates(for: context) {
                let bounds = Self.worldBounds(of: target)
                guard toolBounds.intersects(bounds) else { continue }
                if inside(ahead, target, bounds) {
                    pushesIn = true
                    break
                }
                if inside(behind, target, bounds) || inside(far, target, bounds) {
                    touchesBody = true
                }
            }
        }
        let resolved = BooleanOverride.autoResolved(
            isFaceSource: isFaceSource, distance: distance,
            pushesIn: pushesIn, touchesBody: touchesBody)
        context.booleanOverride = resolved
        // A face's prism already previews this Boolean (Auto follows the
        // drag's sign); a sketch profile's validity depends on it.
        if !isFaceSource { rebuildToolPreview(&context) }
        toolContext = context
    }
}
