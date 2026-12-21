//
//  EditorViewModel+SketchMenuAndDimensions.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Sketch menu, constraint glyphs, mirror, dimensions, make construction/regular.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Every visible sketch lying in `plane` (either facing), oldest first.
    nonisolated static func visibleSketches(onPlane plane: SketchPlane, in sketches: [Sketch]) -> [Sketch] {
        sketches.filter { !$0.isHidden && SketchTransform.frameMap(from: $0.plane, to: plane) != nil }
    }

    /// The Sketch button's "N shapes": connected groups of non-construction
    /// entities (a closed rectangle of four lines is one shape, a lone circle
    /// another), so the count reads the way the user drew, not per segment.
    nonisolated static func shapeCount(of sketch: Sketch) -> Int {
        let entities = sketch.regularEntities
        var seen = Set<UUID>()
        var count = 0
        for entity in entities where !seen.contains(entity.id) {
            seen.formUnion(ProfileDetector.connectedEntityIDs(from: entity.id, in: entities))
            count += 1
        }
        return count
    }

    /// The Sketch button's plane label: an origin plane by its view name, a
    /// construction plane as such, anything else (a face) as custom.
    nonisolated static func planeName(of plane: SketchPlane, constructionPlanes: [ConstructionPlane]) -> String {
        let n = simd_normalize(plane.normal)
        if abs(simd_dot(plane.origin, n)) < 1e-6 {
            if abs(abs(n.y) - 1) < 1e-9 { return L("Top plane") }
            if abs(abs(n.z) - 1) < 1e-9 { return L("Front plane") }
            if abs(abs(n.x) - 1) < 1e-9 { return L("Right plane") }
        }
        if constructionPlanes.contains(where: { SketchTransform.frameMap(from: $0.plane, to: plane) != nil }) {
            return L("Construction plane")
        }
        return L("Custom plane")
    }

    func renameActiveSketch(to name: String) {
        guard let sketch = activeSketch else { return }
        renameItem(.sketch(sketch.id), to: name)
        session.save()
    }

    func beginMoveSketchToPlane() {
        guard mode.isSketching, activeSketch != nil else { return }
        cancelSymmetryAxisPick()
        cancelSketchMirrorPick()
        isPickingSketchHostPlane = true
    }

    func cancelMoveSketchToPlane() {
        isPickingSketchHostPlane = false
    }

    /// The pick's tap: a plane re-hosts the sketch (one undo step, features
    /// follow) and the camera turns head-on to it; a curved wall keeps
    /// waiting; empty sky, or the plane it is already on, ends the pick.
    func completeMoveSketchToPlane(ray: Ray) {
        guard let sketch = activeSketch else {
            isPickingSketchHostPlane = false
            return
        }
        switch sketchTarget(under: ray, originTiles: false) {
        case .refused:
            return
        case .nothing:
            isPickingSketchHostPlane = false
        case .plane(let plane):
            isPickingSketchHostPlane = false
            guard SketchTransform.frameMap(from: sketch.plane, to: plane) == nil else { return }
            changeSketchPlane(of: sketch.id, to: plane)
            cameraControl?.moveCameraHeadOn(to: plane)
        }
    }

    /// Sketch ▸ Merge Sketches: fold every other visible sketch on this
    /// plane into the active one in one undo step (`SketchMerge`). Features
    /// built from them follow and rebuild in the same step. Refuses, with
    /// the reason, rather than drop or reshape geometry.
    func mergeSketchesOnActivePlane() {
        guard let target = activeSketch else { return }
        let sources = otherSketchesOnActivePlane
        guard !sources.isEmpty else { return }
        switch SketchMerge.merge(sources, into: target, features: session.document.features) {
        case .failure(let failure):
            errorMessage = failure.message
        case .success(let result):
            let ids = Set(sources.map(\.id))
            guard let command = MergeSketchesCommand(
                target: target.id, sources: ids, merged: result.merged,
                features: result.features, document: session.document)
            else { return }
            session.performWithSketchRebuild(command, sketchIDs: ids.union([target.id])) { [weak self] in
                self?.session.save()
            }
        }
    }

    /// Sketch ▸ New Sketch on Same Plane: finish this sketch and start a separate,
    /// empty one on the same plane with Line armed; the camera stays.
    func newSketchHere() {
        guard let sketch = activeSketch else { return }
        let plane = sketch.plane
        finishSketch()
        beginSketch(on: plane, tool: .line, moveCamera: false, reuseExisting: false)
    }

    func cancelSymmetryAxisPick() {
        pendingSymmetryEntityIDs = []
    }

    func completeSymmetryAxisPick(_ axisID: UUID) {
        guard isPickingSymmetryAxis, let sketch = activeSketch,
              !pendingSymmetryEntityIDs.contains(axisID),
              case let .line(_, a, b)? = sketch.entities.first(where: { $0.id == axisID }),
              simd_distance(a, b) > 1e-8,
              pendingSymmetryEntityIDs.count == 2,
              let first = sketch.entities.first(where: { $0.id == pendingSymmetryEntityIDs[0] }),
              let second = sketch.entities.first(where: { $0.id == pendingSymmetryEntityIDs[1] }) else { return }
        let ids = pendingSymmetryEntityIDs
        let axisRef = ConstraintRef(entityID: axisID, role: .whole)
        let refs: [ConstraintRef]
        switch (first, second) {
        case (.circle, .circle):
            refs = ids.map { ConstraintRef(entityID: $0, role: .whole) } + [axisRef]
        case let (.line(_, p, q), .line(_, r, s)):
            guard simd_distance(p, q) > 1e-8, simd_distance(r, s) > 1e-8 else { return }
            let direction = simd_normalize(b - a)
            func reflected(_ point: SIMD2<Double>) -> SIMD2<Double> {
                let foot = a + direction * simd_dot(point - a, direction)
                return 2 * foot - point
            }
            let direct = simd_distance_squared(reflected(p), r) + simd_distance_squared(reflected(q), s)
            let reversed = simd_distance_squared(reflected(p), s) + simd_distance_squared(reflected(q), r)
            // Persist the closest endpoint correspondence, not a solve-time heuristic.
            // Five refs encode two point pairs sharing the axis in one relationship.
            let reverse = reversed < direct
            refs = [ConstraintRef(entityID: ids[0], role: .endpointA),
                    ConstraintRef(entityID: ids[1], role: reverse ? .endpointB : .endpointA), axisRef,
                    ConstraintRef(entityID: ids[0], role: .endpointB),
                    ConstraintRef(entityID: ids[1], role: reverse ? .endpointA : .endpointB)]
        default: return
        }
        let constraint = SketchConstraint(kind: .symmetric, refs: refs)
        if commitAppliedConstraints(.symmetric, constraints: [constraint],
                                    operandOrder: ids, axisAnchor: axisID) {
            cancelSymmetryAxisPick()
            selectedSketchEntityIDs.removeAll()
            selectedSketchPoints.removeAll()
            selectedDimensionID = nil
            selectedConstraintID = nil
        }
    }

    func canApplyConstraint(_ kind: SketchConstraintKind) -> Bool {
        guard mode.isSketching, !isPickingSymmetryAxis else { return false }
        // Derived rectangle centers currently support only a local Lock.
        // Do not advertise point relationships the solver cannot yet lower.
        if kind != .fixed, let sketch = activeSketch,
           selectedSketchPoints.contains(where: { point in
               point.role == .center && sketch.entities.contains(where: {
                   if case .rect = $0 { return $0.id == point.entityID }; return false
               })
           }) { return false }
        let points = selectedSketchPoints.count
        let lines = selectedLineEntities.count
        let circles = selectedRadiusEntities.count
        let otherEntities = max(0, selectedSketchEntityIDs.count - lines - circles)
        let eligible: Bool
        switch kind {
        case .coincident:
            // A point can lie on the infinite extension of a distinct line.
            // Two whole lines only enable Coincident when an endpoint of one
            // already lies on the other line segment.
            eligible = (points >= 2 && circles == 0 && otherEntities == 0) ||
                (pointAndDistinctLineRefs != nil && circles == 0 && otherEntities == 0) ||
                (points == 0 && lines == 2 && circles == 0 && otherEntities == 0 &&
                 meetingLineCoincidentRefs(selectedLineEntities) != nil)
        case .horizontal, .vertical:
            eligible = (lines >= 1 && circles == 0 && otherEntities == 0) ||
                (points == 2 && lines == 0 && circles == 0 && otherEntities == 0)
        // Spec §3.2: Parallel takes "2+ lines" — parallelism is transitive, so a
        // run of lines chains pairwise. Perpendicular stays strictly 2 (three
        // mutually perpendicular lines are impossible in 2D), and Equal Length
        // keeps its documented pair form.
        case .parallel:
            eligible = lines >= 2 && circles == 0 && otherEntities == 0
        case .perpendicular, .equalLength:
            eligible = lines == 2 && circles == 0 && otherEntities == 0
        case .equalRadius, .concentric:
            eligible = circles == 2 && lines == 0 && otherEntities == 0
        case .tangent:
            eligible = (lines == 1 && circles == 1 && otherEntities == 0) ||
                (lines == 0 && otherEntities == 0 && circleTangentOperands != nil)
        case .midpoint:
            eligible = points == 1 && lines == 1 && circles == 0 && otherEntities == 0
        case .symmetric:
            eligible = (points == 2 && lines == 1 && circles == 0 && otherEntities == 0) ||
                selectedSymmetryEntities.count == 2
        case .fixed:
            return points >= 1 || !selectedSketchEntityIDs.isEmpty
        case .colinear:
            eligible = lines == 2 && circles == 0 && otherEntities == 0
        }
        guard eligible, let sketch = activeSketch else { return false }
        // Symmetric two-entity selection enters axis-picking mode first; its
        // final constraints are checked after the user picks the axis line.
        if kind == .symmetric, selectedSymmetryEntities.count == 2 { return true }
        let candidates = constraintsToApply(kind, in: sketch)
        guard !candidates.isEmpty else { return false }
        if candidates.contains(where: { hasIncompatibleConstraint(kind: $0.kind, on: $0.refs, in: sketch) }) {
            return false
        }
        return candidates.contains { !hasDuplicateOrIncompatibleConstraint(kind: $0.kind, on: $0.refs, in: sketch) }
    }

    func disconnects(_ constraint: SketchConstraint, operands: [ConstraintRef]) -> Bool {
        guard constraint.kind == .coincident || constraint.kind == .midpoint else { return false }
        return constraint.refs.contains { ref in
            operands.contains(ref) || (ref.role == .whole && selectedSketchPoints.isEmpty &&
                                      operands.contains(where: { $0.entityID == ref.entityID }))
        }
    }

    func isImplicitConnectionEndpoint(_ ref: ConstraintRef, in sketch: Sketch) -> Bool {
        guard ref.role == .endpointA || ref.role == .endpointB,
              let entity = sketch.entities.first(where: { $0.id == ref.entityID }) else { return false }
        switch entity {
        case .line, .rect, .arc: return true
        case let .spline(_, points, closed): return !closed && points.count >= 2
        default: return false
        }
    }

    func disconnectSketchSelection() {
        guard canDisconnectSketchSelection, let sketch = activeSketch else { return }
        let operands = disconnectOperands
        var endpoints = sketch.disconnectedEndpoints
        for ref in operands where isImplicitConnectionEndpoint(ref, in: sketch)
            && !endpoints.contains(ref) { endpoints.append(ref) }
        session.perform(DisconnectSketchEndpointsCommand(sketchID: sketch.id,
            beforeConstraints: sketch.constraints,
            afterConstraints: sketch.constraints.filter { !disconnects($0, operands: operands) },
            beforeEndpoints: sketch.disconnectedEndpoints, afterEndpoints: endpoints))
        selectedSketchEntityIDs = []
        selectedSketchPoints = []
        selectedAxisRectangleEdge = nil
        selectedConstraintID = nil
        selectedDimensionID = nil
        session.save()
    }

    func toggleSketchSelectionLock() {
        guard canUnlockSketchSelection else { applyConstraint(.fixed); return }
        guard let sketch = activeSketch,
              let refs = constraintRefs(for: .fixed, in: sketch) else { return }
        var commands: [DocumentCommand] = []
        for (index, constraint) in sketch.constraints.enumerated().reversed()
            where constraint.kind == .fixed && constraint.refs.contains(where: refs.contains) {
            commands.append(RemoveSketchConstraintCommand(sketchID: sketch.id,
                constraint: constraint, index: index))
            let remaining = constraint.refs.filter { !refs.contains($0) }
            if !remaining.isEmpty {
                commands.append(AddSketchConstraintCommand(sketchID: sketch.id,
                    constraint: SketchConstraint(id: constraint.id, kind: .fixed, refs: remaining)))
            }
        }
        guard !commands.isEmpty else { return }
        session.perform(CompositeCommand(title: L("Unlock"), commands: commands))
        session.save()
    }

    /// Apply `kind` to the current selection: build a `SketchConstraint` from
    /// the selected points/entities, append it, re-solve the sketch, and commit
    /// the constraint + any solver-moved geometry in ONE undoable command.
    func applyConstraint(_ kind: SketchConstraintKind) {
        guard canApplyConstraint(kind), let sketch = activeSketch else { return }
        if kind == .symmetric, selectedSymmetryEntities.count == 2 {
            pendingSymmetryEntityIDs = selectedSymmetryEntities
            editingDimension = nil
            selectedDimensionID = nil
            selectedConstraintID = nil
            if case .sketching(let id, _) = mode { mode = .sketching(id, tool: nil) }
            return
        }
        let orderedOperands = selectedSketchEntityOrder.filter { id in
            selectedSketchEntityIDs.contains(id) || selectedSketchPoints.contains { $0.entityID == id }
        }
        _ = commitAppliedConstraints(kind, constraints: constraintsToApply(kind, in: sketch),
                                     operandOrder: orderedOperands)
    }

    func commitAppliedConstraints(
        _ kind: SketchConstraintKind, constraints newConstraints: [SketchConstraint],
        operandOrder orderedOperands: [UUID], axisAnchor: UUID? = nil
    ) -> Bool {
        guard case .sketching(let sketchID, _) = mode, let sketch = activeSketch,
              !newConstraints.isEmpty else { return false }

        // Reject duplicate or mutually incompatible constraints on the same operands.
        var newConstraints = newConstraints
        if kind != .fixed {
            if newConstraints.contains(where: {
                hasIncompatibleConstraint(kind: $0.kind, on: $0.refs, in: sketch)
            }) {
                return false
            }
            newConstraints = newConstraints.filter {
                !hasDuplicateOrIncompatibleConstraint(kind: $0.kind, on: $0.refs, in: sketch)
            }
            guard !newConstraints.isEmpty else { return false }
        } else {
            newConstraints = newConstraints.filter {
                !hasDuplicateOrIncompatibleConstraint(kind: $0.kind, on: $0.refs, in: sketch)
            }
            guard !newConstraints.isEmpty else { return false }
        }

        // Solve the sketch with the new constraint in place; the bridge welds
        // coincident points and pulls under-defined geometry to satisfy it.
        var proposed = sketch
        proposed.constraints.append(contentsOf: newConstraints)

        // Over-constraint guard (spec §2.2): if the added constraint makes the
        // system unsatisfiable (conflicting), refuse it — never corrupt the
        // sketch. `.fixed` (Lock) only pins existing positions, so it can never
        // conflict and is exempt.
        //
        // When adding Perpendicular between two nearly parallel lines, Newton
        // iteration can collapse the free line to zero length instead of
        // rotating it 90°. Seed a rotated initial guess on the unconstrained
        // (or non-anchor) line before judging over-constraint.
        let seededPerpendicular: (sketch: Sketch, anchorID: UUID, movingID: UUID)? = {
            guard kind == .perpendicular, newConstraints.count == 1,
                  newConstraints[0].refs.count == 2 else { return nil }
            let id0 = newConstraints[0].refs[0].entityID
            let id1 = newConstraints[0].refs[1].entityID
            guard let i0 = sketch.entities.firstIndex(where: { $0.id == id0 }),
                  let i1 = sketch.entities.firstIndex(where: { $0.id == id1 }),
                  case let .line(_, a0, b0) = sketch.entities[i0],
                  case let .line(_, a1, b1) = sketch.entities[i1] else { return nil }
            let d0 = b0 - a0, d1 = b1 - a1
            let l0 = simd_length(d0), l1 = simd_length(d1)
            guard l0 > 1e-9, l1 > 1e-9 else { return nil }
            let cross = abs(d0.x * d1.y - d0.y * d1.x)
            guard cross < 0.1 * l0 * l1 else { return nil }
            func isOrientationOrFixedConstrained(_ id: UUID) -> Bool {
                sketch.constraints.contains { c in
                    (c.kind == .horizontal || c.kind == .vertical || c.kind == .fixed) &&
                    c.refs.contains(where: { $0.entityID == id })
                }
            }
            let c0 = isOrientationOrFixedConstrained(id0)
            let c1 = isOrientationOrFixedConstrained(id1)
            let anchorID: UUID
            let movingID: UUID
            let movingIdx: Int
            let movingA: SIMD2<Double>
            let movingB: SIMD2<Double>
            if c0 && !c1 {
                anchorID = id0; movingID = id1; movingIdx = i1; movingA = a1; movingB = b1
            } else if c1 && !c0 {
                anchorID = id1; movingID = id0; movingIdx = i0; movingA = a0; movingB = b0
            } else if AppSettings.shared.anchoredSketchEntity == .firstSelected {
                anchorID = id0; movingID = id1; movingIdx = i1; movingA = a1; movingB = b1
            } else {
                anchorID = id1; movingID = id0; movingIdx = i0; movingA = a0; movingB = b0
            }
            let mid = (movingA + movingB) * 0.5
            let half = (movingB - movingA) * 0.5
            let rotated = SIMD2<Double>(-half.y, half.x)
            var seeded = proposed
            seeded.entities[movingIdx] = .line(id: movingID, a: mid - rotated, b: mid + rotated)
            return (seeded, anchorID, movingID)
        }()

        let usedSeededPerpendicular: Bool
        if kind != .fixed {
            if SketchSolverBridge.residualNorm(proposed) > Self.overConstraintTolerance {
                if let seed = seededPerpendicular,
                   SketchSolverBridge.residualNorm(seed.sketch) <= Self.overConstraintTolerance {
                    proposed = seed.sketch
                    usedSeededPerpendicular = true
                } else {
                    // Stage 3: name the partners of the clash, not just the fact of it.
                    let partners = SketchSolverBridge.conflictPartners(
                        in: proposed,
                        excludingConstraints: Set(newConstraints.map(\.id)),
                        tolerance: Self.overConstraintTolerance)
                    errorMessage = Self.conflictRefusalMessage(
                        adding: Self.constraintTitle(kind), partners: partners, in: proposed)
                    return false
                }
            } else {
                usedSeededPerpendicular = false
            }
        } else {
            usedSeededPerpendicular = false
        }

        // Native fixed-circle Tangent keeps the free line's length and far
        // endpoint, rotating its other end toward the circle. These are only
        // application preferences: release endpoint, then length if a saved
        // relationship makes either incompatible. In particular, retry here
        // after an incompatible preferred whole-line anchor is removed.
        func solveWithTangentLinePreferences(_ candidate: Sketch) -> SketchSolverBridge.Outcome {
            if kind == .tangent {
                let ids = Set(newConstraints.flatMap(\.refs).map(\.entityID))
                let circles = sketch.entities.filter { entity in
                    switch entity {
                    case .circle, .arc: return ids.contains(entity.id)
                    default: return false
                    }
                }
                if circles.count == 2 {
                    var preferred = candidate
                    for circle in circles {
                        let radius: Double
                        switch circle {
                        case let .circle(_, _, r), let .arc(_, _, r, _, _): radius = r
                        default: continue
                        }
                        preferred.dimensions.append(.init(kind: .radius,
                            refs: [.init(entityID: circle.id, role: .center)], value: radius))
                    }
                    let result = SketchSolverBridge.solveOutcome(preferred, movingEntity: nil, dragTarget: nil)
                    if result.converged && result.structuralResidual <= Self.overConstraintTolerance { return result }
                    return SketchSolverBridge.solveOutcome(candidate, movingEntity: nil, dragTarget: nil)
                }
            }
            guard kind == .tangent,
                  let lineID = newConstraints.flatMap(\.refs).map(\.entityID).first(where: { id in
                      sketch.entities.contains { entity in
                          if case .line = entity { return entity.id == id }
                          return false
                      }
                  }),
                  case let .line(_, a, b)? = sketch.entities.first(where: { $0.id == lineID }),
                  simd_length(b - a) > 1e-9 else {
                return SketchSolverBridge.solveOutcome(candidate, movingEntity: nil, dragTarget: nil)
            }
            let circleCenter: SIMD2<Double>? = newConstraints.flatMap(\.refs).compactMap { ref -> SIMD2<Double>? in
                guard ref.entityID != lineID,
                      let entity = sketch.entities.first(where: { $0.id == ref.entityID }) else { return nil }
                switch entity {
                case let .circle(_, center, _), let .arc(_, center, _, _, _): return center
                default: return nil
                }
            }.first
            let farRole: PointRole = {
                guard let center = circleCenter else { return .endpointB }
                return simd_distance(a, center) > simd_distance(b, center) + 1e-9 ? .endpointA : .endpointB
            }()
            var lengthPreferred = candidate
            lengthPreferred.dimensions.append(SketchDimension(kind: .distance, refs: [
                .init(entityID: lineID, role: .endpointA), .init(entityID: lineID, role: .endpointB)
            ], value: simd_length(b - a)))
            var endpointPreferred = lengthPreferred
            endpointPreferred.constraints.append(.init(kind: .fixed,
                refs: [.init(entityID: lineID, role: farRole)]))
            for preferred in [endpointPreferred, lengthPreferred] {
                let outcome = SketchSolverBridge.solveOutcome(preferred, movingEntity: nil, dragTarget: nil)
                if outcome.converged && outcome.structuralResidual <= Self.overConstraintTolerance {
                    return outcome
                }
            }
            return SketchSolverBridge.solveOutcome(candidate, movingEntity: nil, dragTarget: nil)
        }

        // Paired point-first / line-second Midpoint is not a whole-entity
        // anchor. First Selected translates the source to the existing target
        // midpoint; Last Selected preserves the source direction and target's
        // far end, extending the near end about their intersection. These are
        // placement preferences, projected against the ORIGINAL saved system
        // so Locks, dimensions and connections always remain authoritative.
        let midpointPlacement: [SketchEntity]? = {
            guard kind == .midpoint, newConstraints.count == 1,
                  newConstraints[0].refs.count == 2 else { return nil }
            let point = newConstraints[0].refs[0]
            let targetRef = newConstraints[0].refs[1]
            guard point.role == .endpointA || point.role == .endpointB,
                  targetRef.role == .whole,
                  orderedOperands == [point.entityID, targetRef.entityID],
                  case let .line(sourceID, sa, sb)? = sketch.entities.first(where: { $0.id == point.entityID }),
                  case let .line(targetID, ta, tb)? = sketch.entities.first(where: { $0.id == targetRef.entityID })
            else { return nil }
            let selected = point.role == .endpointA ? sa : sb
            let sourceDirection = sb - sa
            let targetDirection = tb - ta
            guard simd_length(sourceDirection) > 1e-9,
                  simd_length(targetDirection) > 1e-9 else { return nil }
            let targets: [SketchEntity]
            if AppSettings.shared.anchoredSketchEntity == .firstSelected {
                let delta = (ta + tb) / 2 - selected
                targets = [.line(id: sourceID, a: sa + delta, b: sb + delta),
                           .line(id: targetID, a: ta, b: tb)]
            } else {
                let determinant = sourceDirection.x * targetDirection.y - sourceDirection.y * targetDirection.x
                guard abs(determinant) > 1e-9 * simd_length(sourceDirection) * simd_length(targetDirection)
                else { return nil } // Parallel/degenerate variants are not paired.
                let offset = ta - selected
                let t = (offset.x * targetDirection.y - offset.y * targetDirection.x) / determinant
                let contact = selected + t * sourceDirection
                let nearA = simd_distance(selected, ta) <= simd_distance(selected, tb)
                targets = [.line(id: sourceID, a: point.role == .endpointA ? contact : sa,
                                 b: point.role == .endpointB ? contact : sb),
                           .line(id: targetID, a: nearA ? 2 * contact - tb : ta,
                                 b: nearA ? tb : 2 * contact - ta)]
            }
            return SketchSolverBridge.solvePointTransform(proposed, targets: targets)
        }()

        // Paired single-line H/V rotates about its first endpoint without
        // shortening the line. Project this placement against the original saved
        // system: existing Locks/drivers override preferences, never get replaced.
        let axisAlignmentPlacement: [SketchEntity]? = {
            guard kind == .horizontal || kind == .vertical, newConstraints.count == 1,
                  newConstraints[0].refs.count == 1,
                  let ref = newConstraints[0].refs.first, ref.role == .whole,
                  case let .line(id, a, b)? = sketch.entities.first(where: { $0.id == ref.entityID }),
                  simd_length(b - a) > 1e-9 else { return nil }
            let length = simd_length(b - a)
            let offset = kind == .horizontal
                ? SIMD2<Double>(b.x < a.x ? -length : length, 0)
                : SIMD2<Double>(0, b.y < a.y ? -length : length)
            let end = a + offset
            return SketchSolverBridge.solvePointTransform(proposed,
                targets: [.line(id: id, a: a, b: end)])
        }()

        // Paired First/Last Selected two-line Parallel rotates the unanchored
        // operand about endpoint A, preserving its length and the chosen anchor.
        // Project against saved relationships rather than persisting preferences.
        let parallelPlacement: [SketchEntity]? = {
            guard kind == .parallel, newConstraints.count == 1,
                  orderedOperands.count == 2 else { return nil }
            var anchorIndex = AppSettings.shared.anchoredSketchEntity == .firstSelected ? 0 : 1
            func isWholeLocked(_ index: Int) -> Bool {
                sketch.constraints.contains { constraint in
                    constraint.kind == .fixed && constraint.refs.contains {
                        $0.entityID == orderedOperands[index] && $0.role == .whole
                    }
                }
            }
            func isOrientationConstrained(_ index: Int) -> Bool {
                sketch.constraints.contains { constraint in
                    (constraint.kind == .horizontal || constraint.kind == .vertical) &&
                    constraint.refs.count == 1 &&
                    constraint.refs[0].role == .whole &&
                    constraint.refs[0].entityID == orderedOperands[index]
                }
            }
            // A saved whole-line Lock (then a whole-line H/V constraint)
            // outranks First/Last selection so the constrained line stays put
            // while the free line tilts to match it.
            if !isWholeLocked(anchorIndex) {
                if isWholeLocked(1 - anchorIndex) {
                    anchorIndex = 1 - anchorIndex
                } else if !isOrientationConstrained(anchorIndex), isOrientationConstrained(1 - anchorIndex) {
                    anchorIndex = 1 - anchorIndex
                }
            }
            func tryAnchor(_ idx: Int) -> [SketchEntity]? {
                let movingIndex = 1 - idx
                guard case let .line(id, a, b)? = sketch.entities.first(where: { $0.id == orderedOperands[movingIndex] }),
                      case let .line(anchorID, anchorA, anchorB)? = sketch.entities.first(where: { $0.id == orderedOperands[idx] }),
                      simd_length(b - a) > 1e-9, simd_length(anchorB - anchorA) > 1e-9
                else { return nil }
                var direction = simd_normalize(anchorB - anchorA)
                if simd_dot(direction, b - a) < 0 { direction = -direction }
                let movingLen = simd_length(b - a)
                let baseTargets: [SketchEntity] = [
                    .line(id: id, a: a, b: a + direction * movingLen),
                    .line(id: anchorID, a: anchorA, b: anchorB)
                ]
                // Preserve radii (and prefer keeping the center near home) for
                // any circle/arc tangent to either line so making two tangent
                // lines parallel never shrinks the circle to a point or flings
                // it far away.
                let lineIDs: Set<UUID> = [id, anchorID]
                let tangentCircleIDs = Set(sketch.constraints.compactMap { c -> UUID? in
                    guard c.kind == .tangent,
                          c.refs.contains(where: { lineIDs.contains($0.entityID) }) else { return nil }
                    return c.refs.first(where: { !lineIDs.contains($0.entityID) })?.entityID
                })
                let tangentCircles = sketch.entities.filter { entity in
                    guard tangentCircleIDs.contains(entity.id) else { return false }
                    switch entity {
                    case .circle, .arc: return true
                    default: return false
                    }
                }
                if !tangentCircles.isEmpty {
                    // When the moving line is tangent to a circle, compute its
                    // exact tilted position around that circle's tangent point
                    // so its length and horizontal position stay unchanged.
                    let movingCircle: (center: SIMD2<Double>, radius: Double)? = sketch.constraints.compactMap { c -> (center: SIMD2<Double>, radius: Double)? in
                        guard c.kind == .tangent,
                              c.refs.contains(where: { $0.entityID == id }),
                              let cid = c.refs.first(where: { $0.entityID != id })?.entityID,
                              let entity = tangentCircles.first(where: { $0.id == cid }) else { return nil }
                        switch entity {
                        case let .circle(_, center, radius), let .arc(_, center, radius, _, _):
                            return (center, radius)
                        default:
                            return nil
                        }
                    }.first
                    var tiltedTargets = baseTargets
                    if let mc = movingCircle {
                        let d = b - a
                        let tOrig = simd_dot(mc.center - a, d) / (movingLen * movingLen)
                        let footOrig = a + d * tOrig
                        var normal = SIMD2<Double>(-direction.y, direction.x)
                        if simd_dot(footOrig - mc.center, normal) < 0 { normal = -normal }
                        let newFoot = mc.center + normal * mc.radius
                        let newA = newFoot - direction * (tOrig * movingLen)
                        let newB = newA + direction * movingLen
                        tiltedTargets = [
                            .line(id: id, a: newA, b: newB),
                            .line(id: anchorID, a: anchorA, b: anchorB)
                        ]
                    }
                    var radiusPreferred = proposed
                    for circle in tangentCircles {
                        let radius: Double
                        switch circle {
                        case let .circle(_, _, r), let .arc(_, _, r, _, _): radius = r
                        default: continue
                        }
                        radiusPreferred.dimensions.append(.init(
                            kind: .radius,
                            refs: [.init(entityID: circle.id, role: .center)],
                            value: radius
                        ))
                    }
                    var centerAndRadiusPreferred = radiusPreferred
                    for circle in tangentCircles {
                        centerAndRadiusPreferred.constraints.append(.init(
                            kind: .fixed,
                            refs: [.init(entityID: circle.id, role: .center)]
                        ))
                    }
                    if let solved = SketchSolverBridge.solvePointTransform(
                        centerAndRadiusPreferred, targets: tiltedTargets, preservingLineID: anchorID
                    ) { return solved }
                    if let solved = SketchSolverBridge.solvePointTransform(
                        radiusPreferred, targets: tiltedTargets, preservingLineID: anchorID
                    ) { return solved }
                }
                return SketchSolverBridge.solvePointTransform(proposed, targets: baseTargets, preservingLineID: anchorID)
            }
            return tryAnchor(anchorIndex) ?? tryAnchor(1 - anchorIndex)
        }()

        // For the paired nonparallel free-line case, native Perpendicular
        // rotates about the intersection of the supporting lines, not the
        // moving segment's midpoint. Saved constraints remain authoritative.
        let perpendicularPlacement: [SketchEntity]? = {
            guard kind == .perpendicular, newConstraints.count == 1,
                  orderedOperands.count == 2,
                  AppSettings.shared.anchoredSketchEntity == .lastSelected,
                  case let .line(id, a, b)? = sketch.entities.first(where: { $0.id == orderedOperands[0] }),
                  case let .line(anchorID, c, d)? = sketch.entities.first(where: { $0.id == orderedOperands[1] })
            else { return nil }
            let moving = b - a, fixed = d - c
            let movingLength = simd_length(moving), fixedLength = simd_length(fixed)
            guard movingLength > 1e-9, fixedLength > 1e-9 else { return nil }
            let determinant = moving.x * fixed.y - moving.y * fixed.x
            guard abs(determinant) > 1e-9 * movingLength * fixedLength else { return nil }
            let offset = c - a
            let pivot = a + moving * ((offset.x * fixed.y - offset.y * fixed.x) / determinant)
            let originalDirection = moving / movingLength
            var targetDirection = SIMD2<Double>(fixed.y, -fixed.x) / fixedLength
            if simd_dot(originalDirection, targetDirection) < 0 { targetDirection = -targetDirection }
            let cosine = simd_dot(originalDirection, targetDirection)
            let sine = originalDirection.x * targetDirection.y - originalDirection.y * targetDirection.x
            func rotate(_ point: SIMD2<Double>) -> SIMD2<Double> {
                let v = point - pivot
                return pivot + SIMD2(cosine * v.x - sine * v.y, sine * v.x + cosine * v.y)
            }
            return SketchSolverBridge.solvePointTransform(proposed, targets: [
                .line(id: id, a: rotate(a), b: rotate(b)), .line(id: anchorID, a: c, b: d)
            ], preservingLineID: anchorID)
        }()

        let preferredAnchor = AppSettings.shared.anchoredSketchEntity == .firstSelected
            ? orderedOperands.first : orderedOperands.last
        // A point-to-point weld averages its input positions before temporary
        // Locks are applied. For the paired shape-to-free-line recipe, seed the
        // free endpoint at the selected shape point first; otherwise the Lock
        // freezes an already-moved circle/rectangle. Do not bypass any saved
        // relationship or dimension on the line, or alter general welding.
        let shapePointPlacement: [SketchEntity]? = {
            guard kind == .coincident, newConstraints.count == 1,
                  let preferredAnchor,
                  let shape = sketch.entities.first(where: { $0.id == preferredAnchor }),
                  { switch shape { case .circle, .rect: return true; default: return false } }(),
                  let shapeRef = newConstraints[0].refs.first(where: { $0.entityID == preferredAnchor }),
                  let anchorPoint = localPoint(shapeRef, in: sketch),
                  let movingRef = newConstraints[0].refs.first(where: { $0.entityID != preferredAnchor }),
                  movingRef.role == .endpointA || movingRef.role == .endpointB,
                  let index = sketch.entities.firstIndex(where: { $0.id == movingRef.entityID }),
                  case let .line(id, a, b) = sketch.entities[index],
                  !sketch.constraints.contains(where: { $0.refs.contains { $0.entityID == id } }),
                  !sketch.dimensions.contains(where: { $0.refs.contains { $0.entityID == id } })
            else { return nil }
            var seeded = proposed
            seeded.entities[index] = .line(id: id,
                a: movingRef.role == .endpointA ? anchorPoint : a,
                b: movingRef.role == .endpointB ? anchorPoint : b)
            seeded.constraints.append(.init(kind: .fixed,
                refs: [.init(entityID: preferredAnchor, role: .whole)]))
            let result = SketchSolverBridge.solveOutcome(seeded, movingEntity: nil, dragTarget: nil)
            guard result.converged, result.structuralResidual <= Self.overConstraintTolerance else { return nil }
            return result.entities
        }()
        // When Coincident pairs a selected point (first) with a whole line
        // (second), translate the line rigidly along its perpendicular so it
        // passes through the point WITHOUT stretching/exploding its length.
        let pointOnLinePlacement: [SketchEntity]? = {
            guard kind == .coincident, newConstraints.count == 1,
                  newConstraints[0].refs.count == 2,
                  let preferredAnchor else { return nil }
            let refs = newConstraints[0].refs
            guard let pointRef = refs.first(where: { $0.role != .whole }),
                  let lineRef = refs.first(where: { $0.role == .whole }),
                  lineRef.entityID != preferredAnchor,
                  let targetPoint = localPoint(pointRef, in: sketch),
                  case let .line(lineID, la, lb)? = sketch.entities.first(where: { $0.id == lineRef.entityID })
            else { return nil }
            let dir = lb - la
            let len = simd_length(dir)
            guard len > 1e-9 else { return nil }
            let unit = dir / len
            let normal = SIMD2<Double>(-unit.y, unit.x)
            let shift = normal * simd_dot(targetPoint - la, normal)
            return SketchSolverBridge.solvePointTransform(
                proposed,
                targets: [.line(id: lineID, a: la + shift, b: lb + shift)]
            )
        }()
        var solvedEntities: [SketchEntity]
        if usedSeededPerpendicular, let seed = seededPerpendicular {
            // Anchor the constrained/preferred line so it stays put while the
            // free line settles cleanly at 90° with its original length.
            var anchored = seed.sketch
            anchored.constraints.append(.init(kind: .fixed,
                refs: [.init(entityID: seed.anchorID, role: .whole)]))
            let outcome = SketchSolverBridge.solveOutcome(anchored, movingEntity: nil, dragTarget: nil)
            if outcome.converged && outcome.structuralResidual <= Self.overConstraintTolerance {
                solvedEntities = outcome.entities
            } else {
                solvedEntities = SketchSolverBridge.solveOutcome(seed.sketch, movingEntity: nil, dragTarget: nil).entities
            }
        } else if let shapePointPlacement {
            solvedEntities = shapePointPlacement
        } else if let pointOnLinePlacement {
            solvedEntities = pointOnLinePlacement
        } else if let perpendicularPlacement {
            solvedEntities = perpendicularPlacement
        } else if let parallelPlacement {
            solvedEntities = parallelPlacement
        } else if let axisAlignmentPlacement {
            solvedEntities = axisAlignmentPlacement
        } else if let midpointPlacement {
            solvedEntities = midpointPlacement
        } else if kind != .fixed, let preferredAnchor {
            func solveAnchored(_ anchor: UUID) -> SketchSolverBridge.Outcome {
                var anchored = proposed
                anchored.constraints.append(.init(kind: .fixed,
                    refs: [.init(entityID: anchor, role: .whole)]))
                if let axisAnchor {
                    anchored.constraints.append(.init(kind: .fixed,
                        refs: [.init(entityID: axisAnchor, role: .whole)]))
                }
                // Equal changes size, not a free line's direction. The preferred
                // operand is already fixed; preserve the other line's direction
                // transiently, just as for a numeric length edit. Never save an
                // angle constraint, and let existing relationships override this.
                let directionID = kind == .equalLength ? orderedOperands.first { id in
                    id != anchor && sketch.entities.contains {
                        if case .line = $0 { return $0.id == id }
                        return false
                    }
                } : nil
                // Native Perpendicular rotates a free line without resizing it.
                // This is a solve preference only, never a persisted dimension;
                // existing point/geometry constraints still take precedence.
                let anchoredWithoutLengthPreference = anchored
                if kind == .perpendicular {
                    for id in orderedOperands where id != anchor {
                        guard let entity = sketch.entities.first(where: { $0.id == id }),
                              case let .line(_, a, b) = entity,
                              simd_length(b - a) > 1e-9 else { continue }
                        anchored.dimensions.append(SketchDimension(kind: .distance, refs: [
                            .init(entityID: id, role: .endpointA),
                            .init(entityID: id, role: .endpointB)
                        ], value: simd_length(b - a)))
                    }
                }
                let tangentCircle: (circle: UUID, line: UUID)? = {
                    guard kind == .tangent,
                          sketch.entities.contains(where: { entity in
                              if case .line = entity { return entity.id == anchor }
                              return false
                          }),
                          let circle = orderedOperands.first(where: { id in
                              sketch.entities.contains { entity in
                                  if case .circle = entity { return entity.id == id }
                                  return false
                              }
                          }) else { return nil }
                    return (circle, anchor)
                }()
                var outcome = kind == .tangent && tangentCircle == nil
                    ? solveWithTangentLinePreferences(anchored)
                    : SketchSolverBridge.solveOutcome(
                        anchored, movingEntity: nil, dragTarget: nil,
                        preservingLineDirection: directionID, preservingTangentCircle: tangentCircle)
                if let pair = tangentCircle,
                   !outcome.converged || outcome.structuralResidual > Self.overConstraintTolerance,
                   case let .circle(_, _, radius)? = sketch.entities.first(where: { $0.id == pair.circle }) {
                    var radiusPreferred = anchoredWithoutLengthPreference
                    radiusPreferred.dimensions.append(SketchDimension(
                        kind: .radius,
                        refs: [.init(entityID: pair.circle, role: .center)],
                        value: radius))
                    outcome = SketchSolverBridge.solveOutcome(
                        radiusPreferred, movingEntity: nil, dragTarget: nil)
                }
                if directionID != nil || tangentCircle != nil || anchored.dimensions.count != anchoredWithoutLengthPreference.dimensions.count,
                   !outcome.converged || outcome.structuralResidual > Self.overConstraintTolerance {
                    outcome = SketchSolverBridge.solveOutcome(
                        anchoredWithoutLengthPreference, movingEntity: nil, dragTarget: nil)
                }
                return outcome
            }

            var outcome = solveAnchored(preferredAnchor)
            if (!outcome.converged || outcome.structuralResidual > Self.overConstraintTolerance),
               orderedOperands.count == 2,
               let alternateAnchor = orderedOperands.first(where: { $0 != preferredAnchor }) {
                outcome = solveAnchored(alternateAnchor)
            }
            if outcome.converged && outcome.structuralResidual <= Self.overConstraintTolerance {
                solvedEntities = outcome.entities
            } else {
                // A saved relationship is stronger than this transient
                // preference. Retry without the temporary anchor.
                solvedEntities = solveWithTangentLinePreferences(proposed).entities
            }
        } else {
            solvedEntities = solveWithTangentLinePreferences(proposed).entities
        }

        var commands: [DocumentCommand] = newConstraints.map {
            AddSketchConstraintCommand(sketchID: sketchID, constraint: $0)
        }
        for (before, after) in zip(sketch.entities, solvedEntities) where before != after {
            commands.append(UpdateSketchEntityCommand(
                sketchID: sketchID, before: before, after: after
            ))
        }
        let title = Self.constraintTitle(kind)
        // Phase D: a constraint can re-solve entity positions — the
        // dependent-feature rebuild lands in the SAME undo step (S6).
        session.performWithSketchRebuild(commands.count == 1
            ? commands[0]
            : CompositeCommand(title: title, commands: commands), sketchID: sketchID
        ) { [weak self] in
            self?.session.save()
        }
        // Keep the user's selected shapes/points selected after applying a
        // constraint so follow-up constraints can be applied immediately.
        return true
    }

    /// Human name of a dimension, value included ("Distance 120.00 mm") —
    /// the items panel row and the stage-3 refusal message share it.
    nonisolated static func dimensionTitle(_ d: SketchDimension) -> String {
        switch d.kind {
        case .distance: L("Distance ") + String(format: "%.2f mm", d.value)
        case .radius: L("Radius ") + String(format: "%.2f mm", d.value)
        case .diameter: L("Diameter ") + String(format: "%.2f mm", d.value)
        case .angle: L("Angle ") + String(format: "%.1f°", d.value * 180 / .pi)
        case .horizontal: L("Width ") + String(format: "%.2f mm", d.value)
        case .vertical: L("Height ") + String(format: "%.2f mm", d.value)
        }
    }

    /// Stage-3 refusal message: name the partners of the clash the refused
    /// add would create, in document order ("Vertical conflicts with
    /// Horizontal, Distance 100.00 mm — not added."). Falls back to the
    /// generic wording when diagnosis produced no partners.
    nonisolated static func conflictRefusalMessage(
        adding title: String,
        partners: SketchSolverBridge.ConflictAttribution,
        in sketch: Sketch
    ) -> String {
        var names: [String] = []
        for c in sketch.constraints where partners.constraintIDs.contains(c.id) {
            names.append(constraintTitle(c.kind))
        }
        for d in sketch.dimensions where partners.dimensionIDs.contains(d.id) {
            names.append(dimensionTitle(d))
        }
        guard !names.isEmpty else {
            return L("\(title) conflicts with the existing constraints — not added.")
        }
        return L("\(title) conflicts with \(names.joined(separator: ", ")) — not added.")
    }

    nonisolated static func constraintTitle(_ kind: SketchConstraintKind) -> String {
        switch kind {
        case .coincident: L("Coincident")
        case .horizontal: L("Horizontal")
        case .vertical: L("Vertical")
        case .parallel: L("Parallel")
        case .perpendicular: L("Perpendicular")
        case .equalLength: L("Equal Length")
        case .equalRadius: L("Equal Radius")
        case .concentric: L("Concentric")
        case .midpoint: L("Midpoint")
        case .symmetric: L("Symmetric")
        case .tangent: L("Tangent")
        case .colinear: L("Colinear")
        case .fixed: L("Lock")
        }
    }

    /// The constraint(s) the current selection produces. Every kind yields
    /// exactly one, EXCEPT Parallel with more than two lines (spec §3.2 allows
    /// "2+"): those chain pairwise — line0∥line1, line1∥line2, … — which is
    /// equivalent to all-parallel because parallelism is transitive, and keeps
    /// each stored constraint in the two-operand form the solver expects.
    func constraintsToApply(
        _ kind: SketchConstraintKind, in sketch: Sketch
    ) -> [SketchConstraint] {
        if kind == .parallel {
            let lines = selectedLineEntities
            if lines.count > 2 {
                return (0..<(lines.count - 1)).map { i in
                    SketchConstraint(kind: .parallel, refs: [
                        ConstraintRef(entityID: lines[i].id, role: .whole),
                        ConstraintRef(entityID: lines[i + 1].id, role: .whole),
                    ])
                }
            }
        }
        guard let refs = constraintRefs(for: kind, in: sketch) else { return [] }
        var constraint = SketchConstraint(kind: kind, refs: refs)
        if kind == .tangent, let pair = circleTangentOperands,
           case let .circle(_, a, ra) = pair[0], case let .circle(_, b, rb) = pair[1] {
            // The midpoint between radius difference and sum is the larger radius.
            // Native deep overlap chooses internal contact; shallow overlap external.
            constraint.circleTangency = simd_length(b - a) < max(ra, rb)
                ? .internalContact : .externalContact
        } else if kind == .tangent, let pair = circleTangentOperands,
                  let arc = pair.first(where: { if case .arc = $0 { return true }; return false }),
                  let circle = pair.first(where: { if case .circle = $0 { return true }; return false }),
                  case let .arc(_, a, ra, _, _) = arc,
                  case let .circle(_, b, rb) = circle {
            constraint.circleTangency = simd_length(b - a) < max(ra, rb)
                ? .internalContact : .externalContact
        }
        return [constraint]
    }

    /// Order-insensitive equality between two constraint operand lists.
    func sameOperandSet(_ a: [ConstraintRef], _ b: [ConstraintRef]) -> Bool {
        guard !a.isEmpty, a.count == b.count else { return false }
        return a.allSatisfy { ref in b.contains(ref) }
            && b.allSatisfy { ref in a.contains(ref) }
    }

    /// Constraint kinds that are mutually exclusive with `kind` on the exact
    /// same operand set (duplicates of `kind` are always blocked too).
    static func incompatibleKinds(with kind: SketchConstraintKind) -> [SketchConstraintKind] {
        switch kind {
        case .horizontal: return [.vertical]
        case .vertical: return [.horizontal]
        case .parallel: return [.perpendicular, .colinear]
        case .perpendicular: return [.parallel, .colinear]
        case .colinear: return [.perpendicular, .parallel]
        default: return []
        }
    }

    /// Returns true when `sketch` already carries a mutually incompatible
    /// constraint (excluding exact duplicates of `kind`) on the same operands.
    func hasIncompatibleConstraint(
        kind: SketchConstraintKind, on refs: [ConstraintRef], in sketch: Sketch
    ) -> Bool {
        guard !refs.isEmpty else { return false }
        let incompat = Self.incompatibleKinds(with: kind)
        guard !incompat.isEmpty else { return false }
        return sketch.constraints.contains { constraint in
            incompat.contains(constraint.kind) && sameOperandSet(constraint.refs, refs)
        }
    }

    /// Returns true when `sketch` already carries `kind` or a mutually
    /// incompatible constraint on the exact same operand set (order-insensitive).
    func hasDuplicateOrIncompatibleConstraint(
        kind: SketchConstraintKind, on refs: [ConstraintRef], in sketch: Sketch
    ) -> Bool {
        guard !refs.isEmpty else { return false }
        let blocked = [kind] + Self.incompatibleKinds(with: kind)
        return sketch.constraints.contains { constraint in
            blocked.contains(constraint.kind) && sameOperandSet(constraint.refs, refs)
        }
    }

    /// Returns true when `sketch` already carries a `.horizontal` or `.vertical`
    /// constraint on the exact same operand set (order-insensitive).
    func hasOrientationConstraint(on refs: [ConstraintRef], in sketch: Sketch) -> Bool {
        hasDuplicateOrIncompatibleConstraint(kind: .horizontal, on: refs, in: sketch)
    }

    /// Picks `.horizontal` when the selected line (or point pair) is closer to
    /// horizontal (`|dx| >= |dy|`), otherwise `.vertical`. Returns nil when the
    /// selection cannot accept an H/V constraint.
    var preferredOrientationConstraint: SketchConstraintKind? {
        guard mode.isSketching, !isPickingSymmetryAxis, let sketch = activeSketch else { return nil }
        let dx: Double
        let dy: Double
        if let line = selectedLineEntities.first,
           let (a, b) = lineEndpoints(line.id, in: sketch) {
            dx = abs(b.x - a.x)
            dy = abs(b.y - a.y)
        } else if selectedSketchPoints.count == 2 {
            let pts = Array(selectedSketchPoints)
            guard let a = localPoint(ConstraintRef(entityID: pts[0].entityID, role: pts[0].role), in: sketch),
                  let b = localPoint(ConstraintRef(entityID: pts[1].entityID, role: pts[1].role), in: sketch)
            else { return nil }
            dx = abs(b.x - a.x)
            dy = abs(b.y - a.y)
        } else {
            return nil
        }
        guard max(dx, dy) > 1e-9 else { return nil }
        return dx >= dy ? .horizontal : .vertical
    }

    /// Map the selection to the ref layout each constraint kind expects
    /// (documented in `SketchSolverBridge`). Returns nil when the selection
    /// does not form the operands for `kind`.
    func constraintRefs(
        for kind: SketchConstraintKind, in sketch: Sketch
    ) -> [ConstraintRef]? {
        let pts = Array(selectedSketchPoints)
        let lines = selectedLineEntities
        let circles = selectedRadiusEntities
        func ref(_ p: SketchPointSelection) -> ConstraintRef {
            ConstraintRef(entityID: p.entityID, role: p.role)
        }
        func whole(_ e: SketchEntity) -> ConstraintRef {
            ConstraintRef(entityID: e.id, role: .whole)
        }
        switch kind {
        case .coincident:
            if pts.count >= 2 { return [ref(pts[0]), ref(pts[1])] }
            if let refs = pointAndDistinctLineRefs { return refs }
            return pts.isEmpty ? meetingLineCoincidentRefs(lines) : nil
        case .horizontal, .vertical:
            if let line = lines.first { return [whole(line)] }
            if pts.count == 2 { return [ref(pts[0]), ref(pts[1])] }
            return nil
        case .parallel, .perpendicular, .equalLength, .colinear:
            guard lines.count == 2 else { return nil }
            return [whole(lines[0]), whole(lines[1])]
        case .equalRadius, .concentric:
            guard circles.count == 2 else { return nil }
            return [
                ConstraintRef(entityID: circles[0].id, role: .center),
                ConstraintRef(entityID: circles[1].id, role: .center),
            ]
        case .tangent:
            if let pair = circleTangentOperands { return pair.map(whole) }
            guard let line = lines.first, let circle = circles.first else { return nil }
            return [whole(line), whole(circle)]
        case .midpoint:
            guard pts.count == 1, let line = lines.first else { return nil }
            return [ref(pts[0]), whole(line)]
        case .symmetric:
            guard pts.count == 2, let line = lines.first else { return nil }
            return [ref(pts[0]), ref(pts[1]), whole(line)]
        case .fixed:
            var refs = pts.map(ref)
            let pointed = Set(pts.map(\.entityID))
            for e in selectedSketchEntities where !pointed.contains(e.id) {
                if let edge = selectedAxisRectangleEdge, edge.id == e.id,
                   selectedSketchEntityIDs == [e.id] {
                    refs.append(ConstraintRef(entityID: e.id, role: .whole, rectangleEdge: edge.index))
                } else {
                    refs.append(whole(e))
                }
            }
            return refs.isEmpty ? nil : refs
        }
    }

    /// Coincident refs when two whole lines already meet within `tolerance`:
    /// either an endpoint-to-endpoint corner (welds the two endpoints) or an
    /// endpoint resting on the other line segment (point-on-line coincident).
    func meetingLineCoincidentRefs(_ lines: [SketchEntity]) -> [ConstraintRef]? {
        guard lines.count == 2,
              case let .line(id0, a0, b0) = lines[0],
              case let .line(id1, a1, b1) = lines[1]
        else { return nil }
        let tolerance = 1e-3
        let endpointCandidates: [(PointRole, PointRole, Double)] = [
            (.endpointA, .endpointA, simd_distance(a0, a1)),
            (.endpointA, .endpointB, simd_distance(a0, b1)),
            (.endpointB, .endpointA, simd_distance(b0, a1)),
            (.endpointB, .endpointB, simd_distance(b0, b1)),
        ]
        if let best = endpointCandidates.min(by: { $0.2 < $1.2 }), best.2 <= tolerance {
            return [
                ConstraintRef(entityID: id0, role: best.0),
                ConstraintRef(entityID: id1, role: best.1),
            ]
        }
        func distanceToSegment(_ p: SIMD2<Double>, _ s0: SIMD2<Double>, _ s1: SIMD2<Double>) -> Double {
            let d = s1 - s0
            let len2 = simd_length_squared(d)
            guard len2 > 1e-12 else { return simd_distance(p, s0) }
            let t = max(0.0, min(1.0, simd_dot(p - s0, d) / len2))
            return simd_distance(p, s0 + t * d)
        }
        let segmentCandidates: [(pointEntity: UUID, role: PointRole, lineEntity: UUID, distance: Double)] = [
            (id0, .endpointA, id1, distanceToSegment(a0, a1, b1)),
            (id0, .endpointB, id1, distanceToSegment(b0, a1, b1)),
            (id1, .endpointA, id0, distanceToSegment(a1, a0, b0)),
            (id1, .endpointB, id0, distanceToSegment(b1, a0, b0)),
        ]
        if let best = segmentCandidates.min(by: { $0.distance < $1.distance }), best.distance <= tolerance {
            return [
                ConstraintRef(entityID: best.pointEntity, role: best.role),
                ConstraintRef(entityID: best.lineEntity, role: .whole),
            ]
        }
        return nil
    }

    /// Compact badge text per constraint kind.
    static func constraintCode(_ kind: SketchConstraintKind) -> String {
        switch kind {
        case .coincident: "⌖"
        case .horizontal: "H"
        case .vertical: "V"
        case .parallel: "∥"
        case .perpendicular: "⊥"
        case .equalLength: "="
        case .equalRadius: "=R"
        case .concentric: "◎"
        case .midpoint: "M"
        case .symmetric: "⧓"
        case .tangent: "T"
        case .colinear: "L"
        case .fixed: "🔒"
        }
    }

    /// Tangent contact geometry for a line-to-circle/arc `.tangent` constraint.
    /// Returns the perpendicular foot on the infinite line (the true tangent
    /// contact point) and a dashed extension segment if the line segment stops
    /// short of that point.
    func lineCircleTangentGeometry(
        _ c: SketchConstraint, in sketch: Sketch
    ) -> (foot: SIMD2<Double>, extension: (SIMD2<Double>, SIMD2<Double>)?, lineStart: SIMD2<Double>, lineEnd: SIMD2<Double>)? {
        guard c.kind == .tangent, c.refs.count == 2 else { return nil }
        var lineEndpointsPair: (SIMD2<Double>, SIMD2<Double>)?
        var circleCenter: SIMD2<Double>?
        for ref in c.refs {
            if let entity = sketch.entities.first(where: { $0.id == ref.entityID }) {
                switch entity {
                case let .line(_, a, b):
                    lineEndpointsPair = (a, b)
                case let .circle(_, center, _), let .arc(_, center, _, _, _):
                    circleCenter = center
                default:
                    break
                }
            }
        }
        guard let (la, lb) = lineEndpointsPair, let center = circleCenter else { return nil }
        let d = lb - la
        let lenSq = simd_dot(d, d)
        guard lenSq > 1e-12 else { return nil }
        let t = simd_dot(center - la, d) / lenSq
        let foot = la + d * t
        let ext: (SIMD2<Double>, SIMD2<Double>)?
        if t < 0 {
            ext = (la, foot)
        } else if t > 1 {
            ext = (lb, foot)
        } else {
            ext = nil
        }
        return (foot, ext, la, lb)
    }

    /// Local-plane anchor of a constraint: the average of its operands' points
    /// (whole-line operands contribute their midpoint via `localPoint`).
    /// For line-circle Tangent constraints, anchor at the exact tangent foot.
    func constraintAnchorLocal(_ c: SketchConstraint, in sketch: Sketch) -> SIMD2<Double>? {
        if let tangent = lineCircleTangentGeometry(c, in: sketch) {
            return tangent.foot
        }
        var sum = SIMD2<Double>(0, 0)
        var n = 0
        for ref in c.refs {
            if let p = localPoint(ref, in: sketch) { sum += p; n += 1 }
        }
        guard n > 0 else { return nil }
        return sum / Double(n)
    }

    /// Tap-select a constraint glyph (clears geometry + dimension selection).
    /// As with `beginDimensionEdit`, a glyph from another sketch opens that
    /// sketch first — `deleteConstraint` only acts on the active one.
    func selectConstraint(_ id: UUID, in sketchID: SketchID? = nil) {
        if let sketchID, activeSketch?.id != sketchID {
            openItemSketch(sketchID)
            guard activeSketch?.id == sketchID else { return }
        }
        editingDimension = nil
        selectedConstraintID = (selectedConstraintID == id) ? nil : id
        selectedDimensionID = nil
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
    }

    /// Select a dimension (from the Items panel) for delete.
    func selectDimension(_ id: UUID) {
        editingDimension = nil
        selectedDimensionID = (selectedDimensionID == id) ? nil : id
        selectedConstraintID = nil
        selectedSketchEntityIDs.removeAll()
        selectedSketchPoints.removeAll()
    }

    /// Remove a constraint (undoable) and re-solve the relaxed sketch so any
    /// geometry it was holding settles.
    func deleteConstraint(_ id: UUID) {
        guard case .sketching(let sketchID, _) = mode,
              let sketch = activeSketch,
              let index = sketch.constraints.firstIndex(where: { $0.id == id }) else { return }
        let constraint = sketch.constraints[index]
        if selectedConstraintID == id { selectedConstraintID = nil }
        session.perform(RemoveSketchConstraintCommand(
            sketchID: sketchID, constraint: constraint, index: index
        ))
        session.save()
    }

    /// Delete the currently selected constraint glyph (contract D): palette /
    /// keyboard Delete route here. `deleteConstraint` clears the selection and
    /// re-solves the relaxed sketch.
    func deleteSelectedConstraint() {
        guard let id = selectedConstraintID else { return }
        deleteConstraint(id)
    }

    /// Mirror the selected entities across the single selected line, linking
    /// each original point to its mirror with a `.symmetric` constraint
    /// (contract D). One undoable `MirrorSketchEntitiesCommand`.
    func mirrorSketchSelection() {
        guard case .sketching(let sketchID, _) = mode,
              let sketch = activeSketch,
              let sel = sketchMirrorAxisAndSources,
              let command = MirrorSketchEntitiesCommand(
                  sketchID: sketchID, sourceEntityIDs: sel.sources,
                  axisEntityID: sel.axis, sketch: sketch
              )
        else { return }
        session.perform(command)
        session.save()
    }

    /// The palette's Mirror while sketching: hold the selected entities and
    /// wait for a tap on the line to mirror them across. A selection that
    /// already names its axis (one line plus the shapes) mirrors at once.
    func beginSketchMirror() {
        let chosen = sketchMirrorSourceIDs
        guard mode.isSketching, !chosen.isEmpty, let sketch = activeSketch else { return }
        cancelSymmetryAxisPick()
        // Keep the user's selection order where there is one.
        let ordered = selectedSketchEntityOrder.filter { chosen.contains($0) }
        let rest = sketch.entities.map(\.id).filter { chosen.contains($0) && !ordered.contains($0) }
        pendingSketchMirrorIDs = ordered + rest
    }

    func cancelSketchMirrorPick() {
        pendingSketchMirrorIDs = []
    }

    /// Mirror sketch shapes across a 3D plane, staying in the model view.
    /// One undo step; Keep Originals off removes the sources in that step.
    func mirrorSketchShapes(_ target: (sketchID: SketchID, ids: Set<UUID>), across plane: SketchPlane) {
        guard let sketch = session.document.sketches.first(where: { $0.id == target.sketchID }) else { return }
        let sources = sketch.entities.filter { target.ids.contains($0.id) }
        guard !sources.isEmpty else { return }
        var commands: [DocumentCommand] = []
        let added: [SketchEntity]
        switch SketchPlaneMirror.mirror(sources, on: sketch.plane,
                                        acrossOrigin: plane.origin, normal: plane.normal) {
        case .sameSketch(let entities):
            added = entities
            commands.append(AddSketchEntitiesCommand(sketchID: sketch.id, entities: entities, title: "Mirror"))
        case .newSketch(let mirroredPlane, let entities):
            added = entities
            let copy = Sketch(name: session.document.uniqueSketchName(), plane: mirroredPlane, entities: entities)
            commands.append(AddSketchCommand(sketch: copy, title: "Mirror"))
        }
        if !mirrorKeepsOriginals {
            // The copies were appended, so the sources' indices still hold.
            commands.append(RemoveSketchEntitiesCommand(ids: target.ids, sketch: sketch))
        }
        cancelTool()   // the region pick had opened Extrude
        session.performWithSketchRebuild(CompositeCommand(title: "Mirror", commands: commands),
                                         sketchID: sketch.id) { [weak self] in
            self?.session.save()
        }
        mode = .idle
        selection.removeAll()
        selectedSketchEntityIDs = Set(added.map(\.id))
    }

    func cancelSketchAxisPick() {
        cancelSymmetryAxisPick()
        cancelSketchMirrorPick()
        cancelMoveSketchToPlane()
    }

    /// The tapped line becomes the mirror axis. If it was part of the
    /// selection it is the axis, not a copy — so "select everything, then tap
    /// the centre line" works.
    func completeSketchMirrorPick(axis axisID: UUID) {
        guard case .sketching(let sketchID, _) = mode, let sketch = activeSketch,
              isPickingSketchMirrorAxis else { return }
        let sources = pendingSketchMirrorIDs.filter { $0 != axisID }
        guard !sources.isEmpty,
              let command = MirrorSketchEntitiesCommand(
                  sketchID: sketchID, sourceEntityIDs: sources,
                  axisEntityID: axisID, sketch: sketch)
        else { return }
        session.perform(command)
        session.save()
        cancelSketchMirrorPick()
        // Select the new copies, so a second Mirror or a Move acts on them.
        selectedSketchEntityIDs = Set(command.addedEntities.map(\.id))
        selectedSketchPoints.removeAll()
        selectedDimensionID = nil
        selectedConstraintID = nil
    }

    /// Remove a dimension (undoable).
    func deleteDimension(_ id: UUID) {
        guard case .sketching(let sketchID, _) = mode,
              let sketch = activeSketch,
              let index = sketch.dimensions.firstIndex(where: { $0.id == id }) else { return }
        let dimension = sketch.dimensions[index]
        if selectedDimensionID == id { selectedDimensionID = nil }
        session.perform(RemoveSketchDimensionCommand(
            sketchID: sketchID, dimension: dimension, index: index
        ))
        session.save()
    }

    /// Native free readout placement lasts for the selection; driving dimension
    /// placement is a separate undoable, saved presentation edit. Paired
    /// 2026-09-13 for linear labels too: a measured line's dragged label
    /// returns to its default on reselect, a driving one keeps the drag and
    /// Undo reverts it.
    func moveDimensionLabel(_ label: SketchDimensionLabel, offset: SIMD2<Double>) {
        guard label.kind == .diameter || label.isStandaloneLineLength || label.isRectangleSize,
              offset.x.isFinite, offset.y.isFinite,
              let entityID = label.refs.first?.entityID,
              let sketch = session.document.sketches.first(where: { $0.id == label.sketchID })
        else { return }
        if let dimensionID = label.dimensionID,
           let before = sketch.dimensions.first(where: { $0.id == dimensionID }) {
            var after = before
            after.labelOffset = offset
            guard before != after else { return }
            session.perform(UpdateSketchDimensionCommand(sketchID: sketch.id, before: before, after: after))
        } else {
            temporaryDiameterLabelOffsets[entityID] = offset
        }
    }

    func updateDimensionDraft(_ text: String, sessionID: UUID) {
        guard let edit = editingDimension, edit.sessionID == sessionID else { return }
        let changed = text != edit.text ||
            (dimensionDraft?.sessionID == sessionID && dimensionDraft?.changed == true)
        dimensionDraft = (sessionID, text, changed)
        if editingDimension?.validationMessage != nil {
            editingDimension?.validationMessage = nil
        }
    }

    func finishDimensionEditOnClickAway() {
        guard let edit = editingDimension else { return }
        let text = dimensionDraft?.sessionID == edit.sessionID
            ? dimensionDraft!.text : edit.text
        // Merely inspecting a badge must not create an extra history step.
        guard text != edit.text else {
            cancelDimensionEdit()
            return
        }
        commitDimensionEdit(text)
        if editingDimension?.validationMessage != nil {
            cancelDimensionEdit()
            showNotice(L("Invalid expression."))
        }
    }

    /// Radius of a circular entity (circle/arc/polygon); nil otherwise.
    static func entityRadius(_ e: SketchEntity) -> Double? {
        switch e {
        case let .circle(_, _, r), let .arc(_, _, r, _, _), let .polygon(_, _, r, _, _): return r
        default: return nil
        }
    }

    func sketchEntity(_ id: UUID, in sketch: Sketch) -> SketchEntity? {
        sketch.entities.first { $0.id == id }
    }

    /// Plane-local position of a constraint ref's point on its entity.
    func localPoint(_ ref: ConstraintRef, in sketch: Sketch) -> SIMD2<Double>? {
        if ref.role == .center,
           let (a, b) = RectangleConstruction.centerDiagonalReferences(ref.entityID, in: sketch),
           let first = localPoint(a, in: sketch), let opposite = localPoint(b, in: sketch) {
            return (first + opposite) / 2
        }
        guard let e = sketchEntity(ref.entityID, in: sketch) else { return nil }
        if ref.role == .whole, let index = ref.rectangleEdge,
           let edge = RectangleConstruction.axisEdge(e, index: index) {
            return (edge.a + edge.b) / 2
        }
        switch (e, ref.role) {
        case let (.line(_, a, _), .endpointA): return a
        case let (.line(_, _, b), .endpointB): return b
        case let (.rect(_, mn, _), .endpointA): return mn
        case let (.rect(_, _, mx), .endpointB): return mx
        case let (.rect(_, lo, hi), .center): return (lo + hi) / 2
        case let (.line(_, a, b), .whole): return (a + b) / 2
        case let (.arc(_, c, r, start, _), .endpointA):
            return SketchEntity.arcPoint(center: c, radius: r, angle: start)
        case let (.arc(_, c, r, _, end), .endpointB):
            return SketchEntity.arcPoint(center: c, radius: r, angle: end)
        default:
            switch e {
            case let .circle(_, c, _), let .arc(_, c, _, _, _),
                 let .ellipse(_, c, _, _, _), let .polygon(_, c, _, _, _):
                return c
            default: return nil
            }
        }
    }

    func lineEndpoints(_ id: UUID, in sketch: Sketch) -> (SIMD2<Double>, SIMD2<Double>)? {
        guard case let .line(_, a, b)? = sketchEntity(id, in: sketch) else { return nil }
        return (a, b)
    }

    /// Local-space geometry for a dimension: (label anchor, annotation line
    /// endpoints). Kind-specific; falls back to the anchor for degenerate refs.
    func dimensionGeometry(
        kind: DimensionKind, refs: [ConstraintRef], in sketch: Sketch
    ) -> (anchor: SIMD2<Double>, start: SIMD2<Double>, end: SIMD2<Double>)? {
        switch kind {
        case .distance:
            guard refs.count == 2 else { return nil }
            // point-to-line if exactly one ref is a whole line.
            let wholes = refs.filter { $0.role == .whole }
            if wholes.count == 1, let lineRef = wholes.first,
               let pointRef = refs.first(where: { $0.role != .whole }),
               let p = localPoint(pointRef, in: sketch),
               let (la, lb) = lineEndpoints(lineRef.entityID, in: sketch) {
                let proj = closestPointOnSegment(p, la, lb)
                return (( p + proj) / 2, p, proj)
            }
            guard let a = localPoint(refs[0], in: sketch),
                  let b = localPoint(refs[1], in: sketch) else { return nil }
            return ((a + b) / 2, a, b)
        case .horizontal, .vertical:
            // Explicit edge selection takes priority over creation-side defaults.
            guard refs.count == 2, let a = localPoint(refs[0], in: sketch),
                  let b = localPoint(refs[1], in: sketch) else { return nil }
            let lo = SIMD2(min(a.x, b.x), min(a.y, b.y)), hi = SIMD2(max(a.x, b.x), max(a.y, b.y))
            let retainedSize = selectedSketchEntityIDs.isEmpty && selectedSketchPoints.isEmpty &&
                sketch.dimensions.contains { $0.id == selectedDimensionID && $0.kind == kind && $0.refs == refs }
            if let pick = selectedAxisRectangleEdge,
               (selectedSketchEntityIDs == [pick.id] || retainedSize),
               refs.allSatisfy({ $0.entityID == pick.id }),
               let entity = sketchEntity(pick.id, in: sketch),
               let edge = RectangleConstruction.axisEdge(entity, index:
                    (kind == .horizontal) == (pick.index % 2 == 0)
                        ? pick.index : (pick.index + 3) % 4) {
                return ((edge.a + edge.b) / 2, edge.a, edge.b)
            }
            // Creation direction determines default leader sides, independently
            // of the solver's center/lower-left sizing policy. Legacy center
            // rectangles without direction metadata keep their old defaults.
            if refs[0].entityID == refs[1].entityID,
               case .rect? = sketchEntity(refs[0].entityID, in: sketch),
               let corner = sketch.rectangleSizingAnchors[refs[0].entityID]?.annotationCornerUsesMax {
                let s: SIMD2<Double>, e: SIMD2<Double>
                if kind == .horizontal {
                    let y = corner.x ? hi.y : lo.y
                    s = SIMD2(lo.x, y); e = SIMD2(hi.x, y)
                } else {
                    let x = corner.y ? lo.x : hi.x
                    s = SIMD2(x, lo.y); e = SIMD2(x, hi.y)
                }
                return ((s + e) / 2, s, e)
            }
            if kind == .horizontal {
                let s = lo, e = SIMD2(hi.x, lo.y)
                return ((s + e) / 2, s, e)
            }
            if refs[0].entityID == refs[1].entityID,
               case .rect? = sketchEntity(refs[0].entityID, in: sketch) {
                let s = lo, e = SIMD2(lo.x, hi.y)
                return ((s + e) / 2, s, e)
            }
            let s = SIMD2(hi.x, lo.y), e = hi
            return ((s + e) / 2, s, e)
        case .radius, .diameter:
            guard let ref = refs.first,
                  let e = sketchEntity(ref.entityID, in: sketch),
                  let r = Self.entityRadius(e),
                  let c = localPoint(ConstraintRef(entityID: ref.entityID, role: .center), in: sketch)
            else { return nil }
            if kind == .radius, case let .polygon(_, _, _, _, angle) = e {
                let end = c + SIMD2(cos(angle), sin(angle)) * r
                return ((c + end) / 2, c, end)
            }
            if kind == .radius, case let .arc(_, _, _, angle, _) = e {
                let end = c + SIMD2(cos(angle), sin(angle)) * r
                return ((c + end) / 2, c, end)
            }
            let end = c + SIMD2(r, 0)
            let start = kind == .diameter ? c - SIMD2(r, 0) : c
            return (c + SIMD2(r * 0.5, 0), start, end)
        case .angle:
            if refs.count == 1, let ref = refs.first,
               case let .arc(_, c, r, start, end)? = sketchEntity(ref.entityID, in: sketch) {
                let mid = start + SketchEntity.arcSweep(startAngle: start, endAngle: end) / 2
                let direction = SIMD2(cos(mid), sin(mid))
                return (c + direction * r * 1.7,
                        c + SIMD2(cos(start), sin(start)) * r,
                        c + SIMD2(cos(end), sin(end)) * r)
            }
            guard refs.count == 2,
                  let (a1, b1) = lineEndpoints(refs[0].entityID, in: sketch),
                  let (a2, b2) = lineEndpoints(refs[1].entityID, in: sketch) else { return nil }
            let anchor = (a1 + b1 + a2 + b2) / 4
            return (anchor, (a1 + b1) / 2, (a2 + b2) / 2)
        }
    }

    func closestPointOnSegment(
        _ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>
    ) -> SIMD2<Double> {
        let ab = b - a
        let len2 = simd_length_squared(ab)
        guard len2 > 1e-12 else { return a }
        let t = simd_dot(p - a, ab) / len2
        return a + ab * t
    }

    /// Measured value of a dimension in DISPLAY units (degrees for angle).
    func measuredValue(kind: DimensionKind, refs: [ConstraintRef], in sketch: Sketch) -> Double? {
        switch kind {
        case .distance:
            guard let g = dimensionGeometry(kind: kind, refs: refs, in: sketch) else { return nil }
            return simd_distance(g.start, g.end)
        case .horizontal, .vertical:
            guard refs.count == 2, let a = localPoint(refs[0], in: sketch),
                  let b = localPoint(refs[1], in: sketch) else { return nil }
            return kind == .horizontal ? abs(b.x - a.x) : abs(b.y - a.y)
        case .radius:
            guard let ref = refs.first, let e = sketchEntity(ref.entityID, in: sketch) else { return nil }
            return Self.entityRadius(e)
        case .diameter:
            guard let ref = refs.first, let e = sketchEntity(ref.entityID, in: sketch) else { return nil }
            return Self.entityRadius(e).map { $0 * 2 }
        case .angle:
            if refs.count == 1, let ref = refs.first,
               case let .arc(_, _, _, start, end)? = sketchEntity(ref.entityID, in: sketch) {
                return SketchEntity.arcSweep(startAngle: start, endAngle: end) * 180 / .pi
            }
            guard refs.count == 2,
                  let (a1, b1) = lineEndpoints(refs[0].entityID, in: sketch),
                  let (a2, b2) = lineEndpoints(refs[1].entityID, in: sketch) else { return nil }
            let d1 = b1 - a1, d2 = b2 - a2
            let n1 = simd_length(d1), n2 = simd_length(d2)
            guard n1 > 1e-9, n2 > 1e-9 else { return nil }
            let cosA = min(max(simd_dot(d1, d2) / (n1 * n2), -1), 1)
            return acos(cosA) * 180 / .pi
        }
    }

    static func lineLengthRefs(_ id: UUID) -> [ConstraintRef] {
        [.init(entityID: id, role: .endpointA), .init(entityID: id, role: .endpointB)]
    }

    static func rectCornerRefs(_ id: UUID) -> [ConstraintRef] {
        [ConstraintRef(entityID: id, role: .endpointA), ConstraintRef(entityID: id, role: .endpointB)]
    }

    /// The native badge preserves geometry and, for a plain numeric driver,
    /// replaces its type/value in place rather than adding another driver.
    func canChooseLineDimensionKind(_ label: SketchDimensionLabel) -> Bool {
        guard label.isStandaloneLineLength,
              editingDimension == nil,
              let sketch = activeSketch, let candidate = dimensionCandidate else { return false }
        let dimensions = sketch.dimensions.filter {
            $0.refs.count == label.refs.count && $0.refs.allSatisfy(label.refs.contains)
        }
        if let id = label.dimensionID {
            guard dimensions.count == 1, dimensions[0].id == id,
                  dimensions[0].formula == nil else { return false }
        } else if !dimensions.isEmpty { return false }
        return label.refs == candidate.refs && dimensionKindChoices.count == 3
    }

    func chooseLineDimensionKind(_ kind: DimensionKind, label: SketchDimensionLabel) {
        guard canChooseLineDimensionKind(label), dimensionKindChoices.contains(kind),
              let before = activeSketch, before.id == label.sketchID,
              let id = label.refs.first?.entityID, label.kind != kind,
              let value = measuredValue(kind: kind, refs: label.refs, in: before) else { return }
        let oldDimension = label.dimensionID.flatMap { dimensionID in
            before.dimensions.first { $0.id == dimensionID }
        }
        var newDimension = oldDimension
        newDimension?.kind = kind
        newDimension?.value = value
        newDimension?.displayExpression = nil
        let command = SetLineDimensionKindCommand(sketchID: before.id, entityID: id,
            before: before.lineDimensionKinds[id], after: kind == .distance ? nil : kind,
            beforeDimension: oldDimension, afterDimension: newDimension)
        session.perform(command)
        clearLineDimensionSelection(for: command)
    }

    /// A keypad unit token as a `DisplayUnit`. "deg" is an angle unit and has
    /// no length meaning, so it maps to nil and the value is left alone.
    nonisolated static func lengthUnit(forSuffix suffix: String?) -> DisplayUnit? {
        switch suffix {
        case "mm": .millimeters
        case "cm": .centimeters
        case "m": .meters
        case "in": .inches
        case "ft": .feet
        default: nil
        }
    }

    /// Number → clean editable string (drops trailing zeros).
    static func dimensionFieldText(_ value: Double, lengthUnit: DisplayUnit? = nil) -> String {
        if abs(value - value.rounded()) < 1e-6 {
            return String(Int(value.rounded()))
        }
        let scale = lengthUnit == .millimeters || lengthUnit == .inches || lengthUnit == .feet
            ? 10000.0 : 1000.0
        return String(format: "%g", (value * scale).rounded() / scale)
    }

    /// Dimension labels to render in the sketch overlay: existing driving
    /// dimensions plus the live selection candidate (if any and not already an
    /// existing dimension over the same refs).
    /// Sketches whose annotations (dimensions, constraint glyphs) should draw.
    /// Dimensions use the active sketch during editing; otherwise visible sketches
    /// may contribute when the user has
    /// asked annotations to persist — "Constraint & Locked Dimension
    /// Visibility". Without that, leaving a sketch hides the very dimensions
    /// that define it, and a second sketch's dimensions are never visible at all.
    /// The active sketch is included even when hidden, because `openItemSketch`
    /// renders a hidden sketch while it is being edited.
    func annotatedSketches(alwaysShow: Bool,
                                   restrictDimensionsToActiveSketch: Bool = false) -> [Sketch] {
        let active = activeSketch
        if alwaysShow {
            return session.document.sketches.filter { sketch in
                guard !sketch.isHidden || sketch.id == active?.id else { return false }
                // Native suppresses other sketches' locked dimensions while
                // editing, including independent coplanar reference geometry.
                // Outside sketch editing, Always Show still includes all visible
                // sketches. Constraint glyph policy is intentionally unchanged.
                if restrictDimensionsToActiveSketch, let active {
                    return sketch.id == active.id
                }
                return true
            }
        }
        // Keep the active sketch as a candidate; each annotation is filtered
        // below, including a selected glyph or an open dimension editor.
        let entityIDs = selectedSketchEntityIDs.union(selectedSketchPoints.map(\.entityID))
        return session.document.sketches.filter {
            $0.id == active?.id || (!$0.isHidden && $0.entities.contains { entityIDs.contains($0.id) })
        }
    }

    func annotationIsVisible(refs: [ConstraintRef], alwaysShow: Bool,
                                     explicitlySelected: Bool) -> Bool {
        SketchAnnotationVisibility.shows(refs: refs, alwaysShow: alwaysShow,
            selectedEntities: selectedSketchEntityIDs,
            selectedPoints: selectedSketchPoints.map {
                ConstraintRef(entityID: $0.entityID, role: $0.role)
            }, explicitlySelected: explicitlySelected)
    }

    func beginRectangleBaselineEdit(firstCharacter: String) {
        guard canTypeRectangleBaseline else { return }
        dimensionCommitLocked = true
        editingDimension = DimensionEdit(labelID: "pending-rectangle-baseline",
            dimensionID: nil, kind: .distance,
            refs: [.init(entityID: rectangleIDs[0], role: .endpointA),
                   .init(entityID: rectangleIDs[0], role: .endpointB)],
            text: firstCharacter, isPendingRectangleBaseline: true, hardwareInitiated: true)
        // The first typed character is already a draft, not a measured seed.
        // Subsequent hardware keys append rather than selecting/replacing it.
    }

    func beginDimensionEdit(_ label: SketchDimensionLabel) {
        if let tap = lastSketchGeometryTap, tap.sketchID == label.sketchID,
           Date().timeIntervalSince(tap.time) <= Self.sketchDoubleTapWindow,
           label.refs.contains(where: { $0.entityID == tap.entityID }),
           let sketch = activeSketch, sketch.id == tap.sketchID {
            // The label sits over the line, so the second tap of a
            // double-tap lands on it: select the whole contour instead.
            lastSketchGeometryTap = nil
            selectedSketchEntityIDs.formUnion(ProfileDetector.connectedEntityIDs(
                from: tap.entityID, in: sketch.entities))
            sketchSelectionPicked = true
            return
        }
        if activeSketch?.id != label.sketchID {
            openItemSketch(label.sketchID)
            guard activeSketch?.id == label.sketchID else { return }
        }
        // Opening an external badge enters its sketch and keeps its defining
        // geometry selected, so committing does not immediately hide the badge.
        let definingIDs = Set(label.refs.map(\.entityID))
        // A rectangle's baseline/height editor should not discard the other
        // three selected sides (and its other size badge) when opened.
        var keepsSelectedRectangleSide = false
        if label.kind == .distance, label.refs.count == 2,
           label.refs[0].entityID == label.refs[1].entityID,
           Set(label.refs.map(\.role)) == Set([PointRole.endpointA, .endpointB]),
           let group = selectedMigratedRectangleEdges,
           group.contains(label.refs[0].entityID) {
            keepsSelectedRectangleSide = true
        }
        let keepsSelectedCorner = label.kind == .distance &&
            selectedMigratedRectangleCornerEdges.map { definingIDs.isSubset(of: Set($0)) } == true
        if !keepsSelectedRectangleSide && !keepsSelectedCorner &&
            (selectedRectangleDimensionEdges == nil || !definingIDs.isSubset(of: selectedSketchEntityIDs)) {
            selectedSketchEntityIDs = definingIDs
        }
        if !keepsSelectedCorner { selectedSketchPoints.removeAll() }
        selectedConstraintID = nil
        selectedDimensionID = label.dimensionID
        // Locked is the default for every fresh edit: a typed dimension is
        // normally meant to hold, and a sticky unlock would silently stop
        // recording them.
        dimensionCommitLocked = true
        let retainedExpression = label.dimensionID.flatMap { id in
            activeSketch?.dimensions.first(where: { $0.id == id && $0.kind == label.kind })?.displayExpression
        }
        editingDimension = DimensionEdit(
            labelID: label.id,
            dimensionID: label.dimensionID,
            kind: label.kind,
            refs: label.refs,
            // Seed in the display unit so what you edit matches what you read.
            // Angles are unitless. `commitDimensionEdit` converts back.
            text: retainedExpression ?? Self.dimensionFieldText(
                label.kind == .angle || label.isPolygonSideCount
                    ? label.displayValue
                    : AppSettings.shared.unit.display(fromMM: label.displayValue),
                lengthUnit: label.kind == .angle || label.isPolygonSideCount ? nil : AppSettings.shared.unit),
            measuredSeed: retainedExpression == nil && !label.isPolygonSideCount ? label.displayValue : nil,
            isPolygonSideCount: label.isPolygonSideCount,
            axisRectangleEdge: label.axisRectangleEdge
        )
    }

    /// Palette Dimension action uses the stored label when this size is already
    /// driven; otherwise it opens the new selection candidate.
    func beginDimensionForSelection(kind requestedKind: DimensionKind? = nil) {
        guard let cand = dimensionCandidate, let sketch = activeSketch,
              requestedKind.map({ dimensionKindChoices.contains($0) }) ?? true else { return }
        let kind = requestedKind ?? cand.kind
        guard let value = measuredValue(kind: kind, refs: cand.refs, in: sketch) else { return }
        let refs = Set(cand.refs.map { "\($0.entityID)-\($0.role.rawValue)" })
        if let storedLabel = sketchDimensionLabels.first(where: {
            $0.dimensionID != nil && $0.kind == kind &&
            Set($0.refs.map { "\($0.entityID)-\($0.role.rawValue)" }) == refs
        }) {
            beginDimensionEdit(storedLabel)
            return
        }
        // Locked is the default for every fresh edit: a typed dimension is
        // normally meant to hold, and a sticky unlock would silently stop
        // recording them.
        dimensionCommitLocked = true
        editingDimension = DimensionEdit(
            labelID: "candidate",
            dimensionID: nil,
            kind: kind,
            refs: cand.refs,
            // `measuredValue` already returns degrees for `.angle`; lengths are
            // millimetres and must be shown in the display unit, exactly as
            // `beginDimensionEdit` does — the two paths open the same field.
            text: Self.dimensionFieldText(
                kind == .angle
                    ? value
                    : AppSettings.shared.unit.display(fromMM: value),
                lengthUnit: kind == .angle ? nil : AppSettings.shared.unit),
            measuredSeed: value
        )
    }

    /// The native lock key acts on the current size, not an uncommitted draft.
    func canToggleDimensionLock(_ text: String) -> Bool {
        guard let edit = editingDimension else { return false }
        return !edit.isPolygonSideCount && text == edit.text
    }

    func toggleDimensionLock(_ text: String) {
        guard canToggleDimensionLock(text), let edit = editingDimension,
              let sketch = activeSketch else { return }
        if let id = edit.dimensionID {
            guard sketch.dimensions.contains(where: { $0.id == id }) else { return }
            deleteDimension(id)
        } else {
            guard let measured = measuredValue(kind: edit.kind, refs: edit.refs, in: sketch) else { return }
            let offset = edit.kind == .diameter
                ? edit.refs.first.flatMap { temporaryDiameterLabelOffsets[$0.entityID] } : nil
            let dimension = SketchDimension(kind: edit.kind, refs: edit.refs,
                value: edit.kind == .angle ? measured * .pi / 180 : measured,
                labelOffset: offset, rectangleDrivingEdge: edit.axisRectangleEdge)
            // Freeze the actual measured size without solving or moving geometry.
            session.perform(AddSketchDimensionCommand(sketchID: sketch.id, dimension: dimension))
            session.save()
        }
        cancelDimensionEdit()
        selectedDimensionID = nil
        selectedConstraintID = nil
        selectedSketchPoints.removeAll()
        selectedSketchEntityIDs.removeAll()
    }

    func cancelDimensionEdit() {
        dimensionDraft = nil
        editingDimension = nil
    }

    /// Commit the inline field: evaluate the (possibly arithmetic) text, set the
    /// driving value, re-solve, and push one undoable command. On over-defined
    /// refusal the geometry can't reach the value; we still record it and warn.
    func commitDimensionEdit(_ rawText: String) {
        guard let edit = editingDimension,
              case .sketching(let sketchID, _) = mode,
              let sketch = activeSketch else {
            editingDimension = nil
            return
        }
        // Phase D: evaluate against document variables so a dimension can read
        // e.g. "width/2"; store the raw text as the driving formula only when it
        // references a variable/function (a plain number keeps `formula: nil`).
        let additiveMM = edit.kind != .angle && !edit.isPolygonSideCount
            ? ExpressionEvaluator.additiveLengthMM(rawText) : nil
        let untouchedSeed = rawText == edit.text &&
            !(dimensionDraft?.sessionID == edit.sessionID && dimensionDraft?.changed == true)
            ? edit.measuredSeed : nil
        let seededDisplay = untouchedSeed.map {
            edit.kind == .angle ? $0 : AppSettings.shared.unit.display(fromMM: $0)
        }
        guard let parsed = seededDisplay ?? additiveMM ?? ExpressionEvaluator.evaluate(rawText, variables: session.variableValues()) else {
            editingDimension?.validationMessage = ExpressionEvaluator.validationMessage(
                rawText, variables: session.variableValues())
            return
        }
        // An angle is not a length. The scalar evaluator deliberately ignores
        // suffixes, so reject this before dismissal or any geometry/history edit.
        if !edit.isPolygonSideCount, edit.kind != .angle,
           NumericKeypad.trailingUnit(in: rawText) == "deg" {
            editingDimension?.validationMessage = L("Cannot use angle in a length type parameter.")
            return
        }
        if edit.kind == .angle,
           Self.lengthUnit(forSuffix: NumericKeypad.trailingUnit(in: rawText)) != nil {
            editingDimension?.validationMessage = L("Cannot use length in an angle type parameter.")
            return
        }
        // Keep malformed expressions editable; valid out-of-range values dismiss.
        // Paired native 1/0 and 2+ retain the keypad, unlike zero/negative sizes.
        editingDimension = nil
        if edit.isPolygonSideCount {
            // Truncate positive fractional counts, matching the sampled native
            // 3.5 -> 3 edit. Bound before Int conversion/allocation.
            guard parsed.isFinite, parsed >= 3, parsed < 10_001 else {
                showNotice(L("Polygon side count must be between 3 and 10000."))
                return
            }
            guard let id = edit.refs.first?.entityID,
                  let before = sketchEntity(id, in: sketch),
                  case let .polygon(_, center, radius, sides, rotation) = before else { return }
            let count = Int(parsed)
            guard count != sides else { return }
            let after = SketchEntity.polygon(id: id, center: center, radius: radius,
                                            sides: count, rotation: rotation)
            // Existing solver references address the center/radius, neither of
            // which changes. Keep dependent profile rebuild in the same undo.
            session.performWithSketchRebuild(CompositeCommand(title: L("Polygon Sides"), commands: [
                UpdateSketchEntityCommand(sketchID: sketchID, before: before, after: after)
            ]), sketchID: sketchID) { [weak self] in
                self?.session.save()
            }
            return
        }
        // A trailing unit is letters, so `identifiers(in:)` reads "20 cm" as the
        // variable `cm` — which made it a "formula", skipped the unit
        // conversion below, and stored nonsense in `formula`. Strip the unit
        // before asking what the text references.
        let typedUnitSymbol = NumericKeypad.trailingUnit(in: rawText)
        let bodyText = typedUnitSymbol.map {
            String(rawText.trimmingCharacters(in: .whitespaces).dropLast($0.count))
        } ?? rawText
        let formula = additiveMM != nil || ExpressionEvaluator.identifiers(in: bodyText).isEmpty ? nil : rawText
        let isArcSweep = edit.kind == .angle && edit.refs.count == 1 && edit.refs.first.map {
            if case .arc? = sketchEntity($0.entityID, in: sketch) { return true }
            return false
        } == true
        let completesCircle = isArcSweep && parsed == 360
        // Linear dimensions are positive; a full arc turn converts to a circle.
        switch edit.kind {
        case .angle:
            let upperBound = isArcSweep ? 360.0 : 180.0
            guard parsed > 0, parsed < upperBound || completesCircle else {
                showNotice(L("Angle must be between 0° and \(Int(upperBound))°."))
                return
            }
        default:
            guard parsed > 0 else {
                showNotice(L("Dimension must be greater than zero."))
                return
            }
        }
        // Back to the document's units: radians for angles, millimetres for
        // lengths. A formula is NOT converted — its identifiers resolve against
        // document variables, which are already millimetres, so scaling the
        // result would double-convert.
        //
        // An explicit unit typed into the field ("20 cm", the keypad's unit
        // keys) beats the display unit: the evaluator drops the suffix before
        // parsing, so without this "20 cm" in an inches document meant 20
        // inches. `deg` is not a length and only makes sense on an angle.
        let typedUnit = Self.lengthUnit(forSuffix: typedUnitSymbol)
        let parsedMM: Double
        if let untouchedSeed {
            parsedMM = untouchedSeed
        } else if additiveMM != nil || edit.kind == .angle || formula != nil {
            parsedMM = parsed
        } else if let typedUnit {
            parsedMM = typedUnit.mm(fromDisplay: parsed)
        } else {
            parsedMM = AppSettings.shared.unit.mm(fromDisplay: parsed)
        }
        let stored = edit.kind == .angle ? parsedMM * .pi / 180 : parsedMM
        var trimmedBody = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedBody.hasPrefix("=") {
            trimmedBody = String(trimmedBody.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let expressionUnit = edit.kind == .angle ? "deg"
            : (typedUnit?.symbol ?? AppSettings.shared.unit.symbol)
        let previousExpression = edit.dimensionID.flatMap { id in
            sketch.dimensions.first(where: { $0.id == id })?.displayExpression
        }
        let isArithmetic = Double(trimmedBody) == nil
        let retainedScalar = additiveMM != nil ? rawText : isArithmetic ? "(\(trimmedBody)) \(expressionUnit)"
            : "\(trimmedBody) \(expressionUnit)"
        let displayExpression = formula == nil && (isArithmetic || typedUnitSymbol != nil)
            ? (previousExpression == rawText ? rawText : retainedScalar) : nil

        if edit.isPendingRectangleBaseline {
            guard mode.sketchTool == .rect, let base = rectangleBaseline,
                  stored.isFinite, stored > 0 else { return }
            let direction = base.b - base.a
            let length = simd_length(direction)
            guard length > 1e-9 else { return }
            let end = base.a + direction / length * stored
            rectangleBaseline = (base.a, end)
            rectanglePreview = [.line(id: rectangleIDs[0], a: base.a, b: end)]
            rectangleBaselineDimension = dimensionCommitLocked
                ? SketchDimension(kind: .distance, refs: edit.refs, value: stored,
                                  formula: formula, displayExpression: displayExpression) : nil
            return
        }

        var proposed = sketch
        var setup: DocumentCommand
        let candidateDimensionID: UUID
        if let dimID = edit.dimensionID,
           let idx = proposed.dimensions.firstIndex(where: { $0.id == dimID }) {
            let before = proposed.dimensions[idx]
            var after = before
            if before.kind != edit.kind,
               (before.kind == .radius || before.kind == .diameter),
               (edit.kind == .radius || edit.kind == .diameter) {
                // Accepting a converted seed must not rewrite saved source or
                // history. Real edits adopt the displayed quantity and keep ID.
                if dimensionCommitLocked && untouchedSeed != nil { return }
                after.kind = edit.kind
            }
            after.value = stored
            after.formula = formula
            after.displayExpression = displayExpression
            // Accepting an unchanged driving value dismisses the editor, but
            // must not consume Undo or perturb geometry through another solve.
            // Unlocking and changes to the retained source remain real edits.
            if dimensionCommitLocked && after == before { return }
            if let side = edit.axisRectangleEdge {
                after.rectangleLabelEdges = Array(Set((before.rectangleLabelEdges ?? []) + [side])).sorted()
            }
            proposed.dimensions[idx] = after
            candidateDimensionID = dimID
            setup = UpdateSketchDimensionCommand(sketchID: sketchID, before: before, after: after)
        } else {
            let offset = edit.kind == .diameter
                ? edit.refs.first.flatMap { temporaryDiameterLabelOffsets[$0.entityID] } : nil
            let dim = SketchDimension(kind: edit.kind, refs: edit.refs, value: stored,
                                      formula: formula, labelOffset: offset,
                                      displayExpression: displayExpression,
                                      rectangleLabelEdges: edit.axisRectangleEdge.map { [$0] },
                                      rectangleDrivingEdge: edit.axisRectangleEdge)
            proposed.dimensions.append(dim)
            candidateDimensionID = dim.id
            setup = AddSketchDimensionCommand(sketchID: sketchID, dimension: dim)
        }

        // Over-constraint guard (spec §2.2): the solver refuses a dimension on
        // an already fully-solved region / one that conflicts with existing
        // dimensions. Refuse without applying or recording a history step.
        if SketchSolverBridge.residualNorm(proposed) > Self.overConstraintTolerance {
            // A rejected size is an expected sketch interaction, not a modal
            // application error. Native dismisses the editor and shows a notice.
            showNotice(L("This constraint would conflict with existing ones."))
            return
        }

        guard let candidate = proposed.dimensions.first(where: { $0.id == candidateDimensionID }) else { return }
        let editedIDs = Set(edit.refs.map(\.entityID))
        let preferredFarEdge: UUID?
        if edit.kind == .distance, editedIDs.count == 1, let editedID = editedIDs.first,
           let edges = RectangleConstruction.dimensionEdges(containing: editedID, in: sketch) {
            // Paired native workflows: baseline sizing keeps the lower side;
            // height sizing keeps the far baseline. Recover the component
            // even when its single edge was reselected after creation/reload.
            if editedID == edges[0] || editedID == edges[2] {
                preferredFarEdge = RectangleConstruction.baselineAnchor(
                    containing: editedID, in: sketch.entities)
            }
            else if editedID == edges[1] { preferredFarEdge = edges[2] }
            else { preferredFarEdge = nil }
        } else {
            preferredFarEdge = nil
        }
        // Only the first size of a freshly drawn, standalone line has live
        // evidence for a start-point preference. Reselection differs in native;
        // connected sketches and their existing rectangle intent remain untouched.
        let freshLinePoint: ConstraintRef?
        if edit.kind == .distance, edit.dimensionID == nil, mode.sketchTool == .line,
           editedIDs.count == 1, let id = editedIDs.first, id == freshLineSizingID,
           preferredFarEdge == nil,
           case .line? = sketch.entities.first(where: { $0.id == id }),
           sketch.constraints.contains(where: {
               ($0.kind == .horizontal || $0.kind == .vertical) &&
               $0.refs.contains(where: { $0.entityID == id })
           }),
           !sketch.constraints.contains(where: { constraint in
               constraint.refs.contains(where: { $0.entityID == id }) &&
               constraint.refs.contains(where: { $0.entityID != id })
           }),
           !sketch.dimensions.contains(where: { $0.refs.contains(where: { $0.entityID == id }) }) {
            freshLinePoint = .init(entityID: id, role: .endpointA)
        } else { freshLinePoint = nil }
        var solvedEntities = SketchSolverBridge.solveDimensionEdit(
            proposed, dimension: candidate, tolerance: Self.overConstraintTolerance,
            preservingLineID: preferredFarEdge, preservingPoint: freshLinePoint).entities
        // The lock key. Locked — the default —
        // records the value as a driving dimension. Unlocked, the value still
        // drives the solve that runs above, so the geometry lands exactly where
        // it was asked to; it simply is not written down. Unlocking one that
        // already exists deletes it, which is what un-pinning a dimension means.
        var commands: [DocumentCommand] = []
        if completesCircle, let arcID = edit.refs.first?.entityID,
           let arcIndex = solvedEntities.firstIndex(where: { $0.id == arcID }),
           let conversion = ArcDimensionConversion.fullCircle(
                from: solvedEntities[arcIndex], dimensions: sketch.dimensions) {
            // The full-turn angle disappears with the arc. Keep entity and radius
            // dimension identities so other references and undo remain intact.
            solvedEntities[arcIndex] = conversion.circle
            for (index, dimension) in sketch.dimensions.enumerated().reversed()
                where conversion.removedAngleIDs.contains(dimension.id) {
                commands.append(RemoveSketchDimensionCommand(
                    sketchID: sketchID, dimension: dimension, index: index))
            }
            for after in conversion.updatedRadiusDimensions {
                if let before = sketch.dimensions.first(where: { $0.id == after.id }) {
                    commands.append(UpdateSketchDimensionCommand(sketchID: sketchID, before: before, after: after))
                }
            }
            selectedDimensionID = nil
        } else if dimensionCommitLocked {
            commands.append(setup)
        } else if let dimID = edit.dimensionID,
                  let idx = sketch.dimensions.firstIndex(where: { $0.id == dimID }) {
            commands.append(RemoveSketchDimensionCommand(
                sketchID: sketchID, dimension: sketch.dimensions[idx], index: idx))
        }
        for (before, after) in zip(sketch.entities, solvedEntities) where before != after {
            commands.append(UpdateSketchEntityCommand(
                sketchID: sketchID, before: before, after: after
            ))
        }
        guard !commands.isEmpty else { return }
        // Phase D: a dimension re-solves entity positions — the dependent-
        // feature rebuild lands in the SAME undo step (S6).
        session.performWithSketchRebuild(commands.count == 1
            ? commands[0]
            : CompositeCommand(title: L("Dimension"), commands: commands), sketchID: sketchID
        ) { [weak self] in
            self?.session.save()
        }
        if let id = freshLinePoint?.entityID { refreshChainAnchors(lastEntityID: id) }
        if mode.sketchTool == .circle, edit.kind == .radius,
           edit.refs.count == 1, let id = edit.refs.first?.entityID,
           case .circle? = sketchEntity(id, in: sketch) {
            selectedDimensionID = dimensionCommitLocked ? candidateDimensionID : nil
        }
        if mode.sketchTool == nil,
           edit.refs.count == 1, edit.kind == .radius || edit.kind == .diameter,
           let id = edit.refs.first?.entityID,
           case .circle? = sketchEntity(id, in: sketch) {
            clearCircleNumericSelection()
        }
        // A successful corner-size edit ends its point selection. Cancellation
        // and rejected values above retain the point, as in native sketching.
        if selectedMigratedRectangleCornerEdges != nil { selectedSketchPoints.removeAll() }
        if selectedMigratedRectangleEdges != nil { selectedSketchEntityIDs.removeAll() }
        if let pick = selectedAxisRectangleEdge, selectedSketchEntityIDs == [pick.id],
           selectedSketchPoints.isEmpty, edit.kind == .horizontal || edit.kind == .vertical,
           edit.refs.allSatisfy({ $0.entityID == pick.id }) {
            selectedSketchEntityIDs.removeAll()
            // Selection's observer clears its side; keep that presentation
            // metadata without restoring the entity or its manipulation handle.
            selectedAxisRectangleEdge = pick
            selectedDimensionID = dimensionCommitLocked ? candidateDimensionID : nil
        }
    }

    /// The Construct button: flips the mode, and applies the new state to a
    /// picked selection (one undo step) so "make this construction" still works.
    func toggleSketchConstructionMode() {
        guard case .sketching(let sketchID, _) = mode else { return }
        sketchConstructionMode.toggle()
        guard let sketch = activeSketch, !selectedSketchEntityIDs.isEmpty else { return }
        let command = SetConstructionCommand(
            sketchID: sketchID, entityIDs: selectedSketchEntityIDs,
            isConstruction: sketchConstructionMode, sketch: sketch
        )
        guard !command.changedIDs.isEmpty else { return }
        session.perform(command)
    }

    /// Wraps a drawing commit so, in Construct mode, the entities it adds are
    /// flagged construction inside the same undo step. The new IDs are found
    /// by applying the command to a scratch copy of the document.
    func asDrawnGeometry(_ command: DocumentCommand, sketchID: SketchID) -> DocumentCommand {
        guard sketchConstructionMode,
              let before = session.document.sketches.first(where: { $0.id == sketchID })
        else { return command }
        var scratch = session.document
        command.apply(to: &scratch)
        guard let after = scratch.sketches.first(where: { $0.id == sketchID }) else { return command }
        let old = Set(before.entities.map(\.id))
        let added = Set(after.entities.map(\.id)).subtracting(old)
        guard !added.isEmpty else { return command }
        return CompositeCommand(title: command.title, commands: [
            command,
            SetConstructionCommand(sketchID: sketchID, entityIDs: added, isConstruction: true, sketch: after),
        ])
    }

    /// Bulk toggle on the selection: mixed/regular → all construction;
    /// all-construction → all regular.
    func toggleConstructionOnSelection() {
        guard case .sketching(let sketchID, _) = mode,
              let sketch = activeSketch,
              !selectedSketchEntityIDs.isEmpty
        else { return }
        session.perform(SetConstructionCommand(
            sketchID: sketchID,
            entityIDs: selectedSketchEntityIDs,
            isConstruction: !selectionIsConstruction,
            sketch: sketch
        ))
    }
}
