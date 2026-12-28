//
//  EditorViewModel+Transforms.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Sketch move/rotate, scale, rotate around axis, translate/align, mirror, split body.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    static func entityAnchor(_ entity: SketchEntity) -> SIMD2<Double> {
        switch entity {
        case let .line(_, a, b): return (a + b) / 2
        case let .rect(_, lo, hi): return (lo + hi) / 2
        case let .circle(_, c, _), let .arc(_, c, _, _, _),
             let .ellipse(_, c, _, _, _), let .polygon(_, c, _, _, _): return c
        case let .spline(_, points, _):
            guard !points.isEmpty else { return .zero }
            return points.reduce(SIMD2<Double>.zero, +) / Double(points.count)
        }
    }

    func transformedModelSketches(
        _ motion: ModelSketchMotion, baselines: [(sketch: Sketch, ids: Set<UUID>)],
        copy: Bool = false
    ) -> ModelSketchTransformOutcome {
        if copy { return copiedModelSketches(motion, baselines: baselines) }
        var result: [SketchID: Sketch] = [:]
        var added: [Sketch] = []
        for (sketch, ids) in baselines {
            let plane = sketch.plane
            if ids.count == sketch.entities.count {
                // The whole sketch: move its frame. Local geometry, constraints
                // and dimensions are exactly what they were, somewhere else.
                var moved = sketch
                moved.plane = SketchPlane(origin: motion.apply(plane.origin),
                                          xAxis: motion.applyDirection(plane.xAxis),
                                          yAxis: motion.applyDirection(plane.yAxis))
                result[sketch.id] = moved
                continue
            }
            // A subset taken off its plane (tilted, or moved along the
            // normal) becomes a new sketch on the moved frame, as native does;
            // its constraints and dimensions that stay within the subset
            // travel with it, the rest are dropped with the entities.
            let normal = simd_normalize(plane.normal)
            let tilts = abs(simd_dot(motion.applyDirection(normal), normal)) < 1 - 1e-9
            let leaves = abs(simd_dot(motion.apply(plane.origin) - plane.origin, normal)) > 1e-9
            if tilts || leaves {
                let moved = sketch.entities.filter { ids.contains($0.id) }
                let inside: (ConstraintRef) -> Bool = { ids.contains($0.entityID) }
                let split = Sketch(
                    id: splitSketchID(for: sketch.id),
                    name: splitSketchName(for: sketch.id),
                    plane: SketchPlane(origin: motion.apply(plane.origin),
                                       xAxis: motion.applyDirection(plane.xAxis),
                                       yAxis: motion.applyDirection(plane.yAxis)),
                    entities: moved,
                    constructionEntityIDs: sketch.constructionEntityIDs.intersection(ids),
                    constraints: sketch.constraints.filter { $0.refs.allSatisfy(inside) },
                    dimensions: sketch.dimensions.filter { $0.refs.allSatisfy(inside) },
                    lineDimensionKinds: sketch.lineDimensionKinds.filter { ids.contains($0.key) })
                var remainder = sketch
                RemoveSketchEntitiesCommand(ids: ids, sketch: sketch).apply(toSketch: &remainder)
                result[sketch.id] = remainder
                added.append(split)
                continue
            }
            let xImage = motion.applyDirection(plane.xAxis)
            let angle = atan2(simd_dot(simd_cross(plane.xAxis, xImage), normal),
                              simd_dot(plane.xAxis, xImage))
            let localPivot = plane.toLocal(motion.pivot)
            let localShift = SIMD2(simd_dot(motion.translation, plane.xAxis),
                                   simd_dot(motion.translation, plane.yAxis))
            let originals = sketch.entities.filter { ids.contains($0.id) }
            var targets = abs(angle) > 1e-12
                ? SketchTransform.rotate(entities: originals, about: localPivot, angle: angle)
                : originals
            guard targets.count == originals.count else {
                return .refused(L("Rotate a rectangle inside its sketch"))
            }
            targets = SketchTransform.translate(entities: targets, by: localShift)
            var moved = sketch
            let solvable = originals.allSatisfy {
                switch $0 { case .line, .circle, .arc: return true; default: return false }
            }
            if solvable {
                guard let solved = SketchSolverBridge.solvePointTransform(sketch, targets: targets),
                      solved != sketch.entities || targets == originals else {
                    return .refused(L("Locked or constrained sketch parts can't be moved."))
                }
                moved.entities = solved
            } else {
                var byID = [UUID: SketchEntity]()
                for entity in targets { byID[entity.id] = entity }
                moved.entities = sketch.entities.map { byID[$0.id] ?? $0 }
            }
            result[sketch.id] = moved
        }
        return .sketches(updated: result, added: added)
    }

    /// The Copy badge's version of `transformedModelSketches`: the originals
    /// stay exactly as they are and moved copies (fresh entity ids, stable for
    /// the whole drag) are added. A whole sketch becomes a new sketch on the
    /// moved frame; a subset stays in its sketch when the motion keeps it on
    /// the plane, else becomes a new sketch on the moved frame.
    func copiedModelSketches(
        _ motion: ModelSketchMotion, baselines: [(sketch: Sketch, ids: Set<UUID>)]
    ) -> ModelSketchTransformOutcome {
        var updated: [SketchID: Sketch] = [:]
        var added: [Sketch] = []
        for (sketch, ids) in baselines {
            let plane = sketch.plane
            let normal = simd_normalize(plane.normal)
            let movedPlane = SketchPlane(origin: motion.apply(plane.origin),
                                         xAxis: motion.applyDirection(plane.xAxis),
                                         yAxis: motion.applyDirection(plane.yAxis))
            let sources = sketch.entities.filter { ids.contains($0.id) }
            let idMap = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, modelSketchCopyID(for: $0.id)) })
            func remap(_ ref: ConstraintRef) -> ConstraintRef {
                var ref = ref
                ref.entityID = idMap[ref.entityID] ?? ref.entityID
                return ref
            }
            let inside: (ConstraintRef) -> Bool = { ids.contains($0.entityID) }
            let tilts = abs(simd_dot(motion.applyDirection(normal), normal)) < 1 - 1e-9
            let leaves = abs(simd_dot(motion.apply(plane.origin) - plane.origin, normal)) > 1e-9
            let wholeSketch = ids.count == sketch.entities.count
            if wholeSketch || tilts || leaves {
                // Same local geometry on the moved frame, under new ids.
                var copy = Sketch(
                    id: splitSketchID(for: sketch.id), name: splitSketchName(for: sketch.id),
                    plane: movedPlane,
                    entities: sources.map { SketchPatternKit.withID($0, idMap[$0.id]!) },
                    constructionEntityIDs: Set(sketch.constructionEntityIDs.intersection(ids).compactMap { idMap[$0] }),
                    constraints: sketch.constraints.filter { $0.refs.allSatisfy(inside) }.map {
                        SketchConstraint(kind: $0.kind, refs: $0.refs.map(remap), circleTangency: $0.circleTangency)
                    },
                    dimensions: sketch.dimensions.filter { $0.refs.allSatisfy(inside) }.map {
                        var d = $0
                        d.refs = $0.refs.map(remap)
                        return d
                    },
                    lineDimensionKinds: Dictionary(uniqueKeysWithValues: sketch.lineDimensionKinds.compactMap { key, value in
                        idMap[key].map { ($0, value) }
                    }))
                copy.circleRadiusDirections = Dictionary(uniqueKeysWithValues: sketch.circleRadiusDirections.compactMap { key, value in
                    idMap[key].map { ($0, value) }
                })
                // The rest of what makes the sketch behave the same: spline
                // designs, disconnected corners and rectangle bookkeeping.
                copy.splineDesigns = Dictionary(uniqueKeysWithValues: sketch.splineDesigns.compactMap { key, value in
                    idMap[key].map { ($0, value) }
                })
                copy.disconnectedEndpoints = sketch.disconnectedEndpoints.filter(inside).map(remap)
                copy.rectangleSizingAnchors = Dictionary(uniqueKeysWithValues: sketch.rectangleSizingAnchors.compactMap { key, value in
                    idMap[key].map { ($0, value) }
                })
                copy.rotatedRectangleEdges = Dictionary(uniqueKeysWithValues: sketch.rotatedRectangleEdges.compactMap { key, edges in
                    guard let newKey = idMap[key] else { return nil }
                    let mapped = edges.compactMap { idMap[$0] }
                    return mapped.count == edges.count ? (newKey, mapped) : nil
                })
                added.append(copy)
                continue
            }
            // On-plane: the copies join the original sketch, unconstrained.
            let xImage = motion.applyDirection(plane.xAxis)
            let angle = atan2(simd_dot(simd_cross(plane.xAxis, xImage), normal),
                              simd_dot(plane.xAxis, xImage))
            let localPivot = plane.toLocal(motion.pivot)
            let localShift = SIMD2(simd_dot(motion.translation, plane.xAxis),
                                   simd_dot(motion.translation, plane.yAxis))
            var targets = abs(angle) > 1e-12
                ? SketchTransform.rotate(entities: sources, about: localPivot, angle: angle)
                : sources
            guard targets.count == sources.count else {
                return .refused(L("Rotate a rectangle inside its sketch"))
            }
            targets = SketchTransform.translate(entities: targets, by: localShift)
            var grown = sketch
            grown.entities += zip(sources, targets).map { SketchPatternKit.withID($1, idMap[$0.id]!) }
            updated[sketch.id] = grown
        }
        return .sketches(updated: updated, added: added)
    }

    func modelSketchCopyID(for source: UUID) -> UUID {
        if let existing = modelSketchCopyIDs[source] { return existing }
        let fresh = UUID()
        modelSketchCopyIDs[source] = fresh
        return fresh
    }

    func splitSketchID(for source: SketchID) -> SketchID {
        if let existing = modelSketchSplitIdentities[source] { return existing.id }
        let identity = (id: SketchID(), name: session.document.uniqueSketchName())
        modelSketchSplitIdentities[source] = identity
        return identity.id
    }

    func splitSketchName(for source: SketchID) -> String {
        _ = splitSketchID(for: source)
        return modelSketchSplitIdentities[source]!.name
    }

    /// One undo step — the sketch change plus the rebuild of whatever depends
    /// on it (what the native probe showed: dependents re-evaluate).
    func commitModelSketchTransform(
        updated sketches: [SketchID: Sketch], added: [Sketch],
        baselines: [(sketch: Sketch, ids: Set<UUID>)], title: String, copy: Bool = false
    ) {
        var commands: [DocumentCommand] = []
        var ids = Set<SketchID>()
        let copyIDs = Set(modelSketchCopyIDs.values)
        for (sketch, selected) in baselines {
            guard let after = sketches[sketch.id], after != sketch else { continue }
            if after.entities.count > sketch.entities.count {
                // Copies joined their own sketch; the originals are untouched.
                let known = Set(sketch.entities.map(\.id))
                for entity in after.entities where !known.contains(entity.id) {
                    commands.append(AddSketchEntityCommand(sketchID: sketch.id, entity: entity))
                }
            } else if after.entities.count < sketch.entities.count {
                // The subset left for a new sketch (appended below).
                commands.append(RemoveSketchEntitiesCommand(ids: selected, sketch: sketch))
            } else {
                if after.plane != sketch.plane {
                    commands.append(ChangeSketchPlaneCommand(
                        sketchID: sketch.id, before: sketch.plane, after: after.plane))
                }
                if after.entities != sketch.entities {
                    commands.append(UpdateSketchEntitiesCommand(
                        sketchID: sketch.id, before: sketch.entities, after: after.entities))
                }
            }
            ids.insert(sketch.id)
        }
        for sketch in added {
            commands.append(AddSketchCommand(sketch: sketch, title: title))
        }
        modelSketchSplitIdentities.removeAll()
        guard !commands.isEmpty else { return }
        session.performWithSketchRebuild(
            CompositeCommand(title: title, commands: commands), sketchIDs: ids
        ) { [weak self] in
            self?.session.save()
        }
        if copy {
            // The copies are what the gizmo follows from here on.
            let live = Set(session.document.sketches.flatMap { $0.entities.map(\.id) })
            selectedSketchEntityIDs = copyIDs.intersection(live)
        }
    }

    func beginModelSketchMove() -> Bool {
        let targets = modelSketchSelection
        guard !targets.isEmpty, let origin = gizmoOrigin else { return false }
        modelSketchCopyIDs.removeAll() // fresh copy ids for each drag
        modelSketchMove = ModelSketchMove(
            baselines: targets,
            pivot: SIMD3(Double(origin.x), Double(origin.y), Double(origin.z)),
            copy: copyOnDrag)
        return true
    }

    func restoreModelSketchBaselines(_ baselines: [(sketch: Sketch, ids: Set<UUID>)]) {
        let previewIDs = Set(modelSketchSplitIdentities.values.map(\.id))
        session.preview { document in
            document.sketches.removeAll { previewIDs.contains($0.id) }
            for (sketch, _) in baselines {
                if let index = document.sketches.firstIndex(where: { $0.id == sketch.id }) {
                    document.sketches[index] = sketch
                }
            }
        }
    }

    /// Live drag preview, outside the undo stack like the body gizmo's.
    func previewModelSketchMotion(_ motion: ModelSketchMotion, title: String) {
        guard var move = modelSketchMove else { return }
        // A copy that hasn't moved would sit unseen on its original.
        if move.copy, motion.isIdentity {
            if move.result != nil {
                restoreModelSketchBaselines(move.baselines)
                move.result = nil
                modelSketchMove = move
            }
            return
        }
        move.title = move.copy ? L("Copy") : title
        switch transformedModelSketches(motion, baselines: move.baselines, copy: move.copy) {
        case let .sketches(updated, added):
            move.result = (updated, added)
            // A split previewed earlier in the drag goes away once the
            // motion is back in the plane.
            let addedIDs = Set(added.map(\.id))
            let stale = Set(modelSketchSplitIdentities.values.map(\.id)).subtracting(addedIDs)
            session.preview { document in
                document.sketches.removeAll { stale.contains($0.id) }
                for (id, sketch) in updated {
                    if let index = document.sketches.firstIndex(where: { $0.id == id }) {
                        document.sketches[index] = sketch
                    }
                }
                for sketch in added {
                    if let index = document.sketches.firstIndex(where: { $0.id == sketch.id }) {
                        document.sketches[index] = sketch
                    } else {
                        document.sketches.append(sketch)
                    }
                }
            }
        case .refused(let reason):
            if !move.noticeShown {
                showNotice(reason)
                move.noticeShown = true
            }
            if move.result != nil {
                restoreModelSketchBaselines(move.baselines)
                move.result = nil
            }
        }
        modelSketchMove = move
    }

    func endModelSketchMove() {
        guard let move = modelSketchMove else { return }
        modelSketchMove = nil
        // The preview mutated the sketches in place; put the baselines back
        // so the command's before/after are the truth and undo lands home.
        restoreModelSketchBaselines(move.baselines)
        guard let result = move.result else {
            modelSketchSplitIdentities.removeAll()
            return
        }
        commitModelSketchTransform(updated: result.updated, added: result.added,
                                   baselines: move.baselines, title: move.title, copy: move.copy)
    }

    func beginScaleEntry() {
        guard !selection.isEmpty || selectedPlane != nil else { return }
        cancelTransientPicks()
        axisEntryPart = nil
        scalePendingFactor = 1
        scaleCopyOnCommit = false
        scaleEntryActive = true
    }

    func cancelScaleEntry() {
        scaleEntryActive = false
        scaleCopyOnCommit = false
    }

    /// Multiply each selected body's uniform scale by `factor`, or scale the
    /// selected construction plane's size.
    func commitScale(factor: Double) {
        scaleEntryActive = false
        let copy = scaleCopyOnCommit
        scaleCopyOnCommit = false
        guard factor > 0.001 else {
            errorMessage = L("Scale factor must be greater than 0.001.")
            return
        }
        if selection.isEmpty, let plane = selectedPlane {
            let newSize = max(0.1, plane.size * factor)
            if copy {
                let clone = ConstructionPlane(plane: plane.plane, size: newSize)
                session.perform(AddConstructionPlaneCommand(plane: clone, title: L("Scale Copy")))
                selectedPlaneID = clone.id
                session.save()
                return
            }
            guard abs(factor - 1) > 1e-9 else { return }
            var after = plane
            after.size = newSize
            session.perform(UpdateConstructionPlaneCommand(
                title: L("Scale"), id: plane.id, before: plane, after: after))
            session.save()
            return
        }
        if copy {
            commitScaleCopy(factor: factor)
            return
        }
        guard abs(factor - 1) > 1e-9 else { return }
        var before = [BodyID: Transform3D]()
        var after = [BodyID: Transform3D]()
        for id in selection {
            guard let body = session.document.body(with: id) else { continue }
            before[id] = body.transform
            var transform = body.transform
            transform.scale *= factor
            after[id] = transform
        }
        guard !after.isEmpty else { return }
        commitTransforms(title: L("Scale"), before: before, after: after)
        session.save()
    }

    /// Copy badge: add scaled duplicates in one undo step (originals keep
    /// their size); the copies become the selection.
    func commitScaleCopy(factor: Double) {
        var document = session.document // local: unique names + revisions
        var commands: [DocumentCommand] = []
        var ids: Set<BodyID> = []
        for id in selection {
            guard let body = session.document.body(with: id) else { continue }
            var transform = body.transform
            transform.scale *= factor
            var clone = Body(
                id: BodyID(),
                name: document.uniqueBodyName(base: body.name),
                transform: transform,
                primitive: body.primitive,
                render: body.render,
                revision: document.nextRevision()
            )
            clone.euclid = body.euclid
            document.bodies.append(clone) // keeps the next name unique
            commands.append(AddBodyCommand(body: clone, title: L("Scale Copy")))
            ids.insert(clone.id)
        }
        guard !commands.isEmpty else { return }
        session.perform(commands.count == 1
            ? commands[0]
            : CompositeCommand(title: L("Scale Copy"), commands: commands))
        selection = ids
        if ids.count == 1, let id = ids.first {
            mode = .selected(id)
        }
        session.save()
    }

    func beginRotateAxisPick() {
        if selection.isEmpty, let plane = selectedPlane {
            cancelTransientPicks()
            cancelTool()
            axisEntryPart = nil
            scaleEntryActive = false
            rotateAxisState = RotateAxisState(before: [:], planeBaseline: plane)
            mode = .rotatingAroundAxis
            return
        }
        guard !selection.isEmpty else { return }
        cancelTransientPicks()
        cancelTool()
        axisEntryPart = nil
        scaleEntryActive = false
        var before = [BodyID: Transform3D]()
        for id in selection {
            if let body = session.document.body(with: id) {
                before[id] = body.transform
            }
        }
        guard !before.isEmpty else { return }
        rotateAxisState = RotateAxisState(before: before)
        mode = .rotatingAroundAxis
    }

    func cancelRotateAxis() {
        var restorePlaneID: ConstructionPlaneID?
        if let state = rotateAxisState {
            if let baseline = state.planeBaseline {
                restorePlaneID = baseline.id
                session.preview { document in
                    if let index = document.planes.firstIndex(where: { $0.id == baseline.id }) {
                        document.planes[index] = baseline
                    }
                }
            }
            if !state.sketchBaselines.isEmpty {
                restoreModelSketchBaselines(state.sketchBaselines)
                modelSketchSplitIdentities.removeAll()
            }
            session.preview { document in
                for (id, original) in state.before {
                    if let index = document.bodyIndex(of: id) {
                        document.bodies[index].transform = original
                    }
                }
            }
        }
        let wasSketchRotate = rotateAxisState?.sketchBaselines.isEmpty == false
        rotateAxisState = nil
        // Its Copy badge goes with the tool; left on, the next body move
        // would duplicate without the badge showing. (After the state is
        // gone, so the badge's own re-preview doesn't fire.)
        if wasSketchRotate { copyOnDrag = false }
        if case .rotatingAroundAxis = mode {
            mode = .idle
            if let restorePlaneID { selectedPlaneID = restorePlaneID }
        }
    }

    /// World-axis button in the pill: the axis runs through the origin.
    func setRotateWorldAxis(_ axis: PatternState.Axis) {
        guard var state = rotateAxisState else { return }
        // A sketch line that was the axis turns with the rest again.
        if let old = state.axisEntityID {
            for index in state.sketchBaselines.indices
            where state.sketchBaselines[index].sketch.entities.contains(where: { $0.id == old }) {
                state.sketchBaselines[index].ids.insert(old)
            }
            state.axisEntityID = nil
        }
        state.axisPoint = .zero
        state.axisDirection = axis.direction
        rotateAxisState = state
        applyRotateAxisPreview()
    }

    func setRotateAngle(_ degrees: Double) {
        guard var state = rotateAxisState, state.hasAxis else { return }
        state.angleDegrees = degrees
        rotateAxisState = state
        applyRotateAxisPreview()
    }

    func applyRotateAxisPreview() {
        guard let state = rotateAxisState,
              let point = state.axisPoint,
              let direction = state.axisDirection
        else { return }
        let radians: Double = state.angleDegrees * Double.pi / 180
        if let baseline = state.planeBaseline {
            let q = simd_quatd(angle: radians, axis: simd_normalize(direction))
            session.preview { document in
                if let index = document.planes.firstIndex(where: { $0.id == baseline.id }) {
                    var updated = baseline
                    updated.plane = SketchPlane(
                        origin: point + q.act(baseline.plane.origin - point),
                        xAxis: q.act(baseline.plane.xAxis),
                        yAxis: q.act(baseline.plane.yAxis)
                    )
                    document.planes[index] = updated
                }
            }
            return
        }
        session.preview { document in
            for (id, original) in state.before {
                if let index = document.bodyIndex(of: id) {
                    document.bodies[index].transform = original.rotated(
                        byRadians: radians, aboutAxisThrough: point, direction: direction
                    )
                }
            }
        }
        guard !state.sketchBaselines.isEmpty else { return }
        // Start from the baselines each time so a split-off preview from an
        // earlier angle never lingers.
        restoreModelSketchBaselines(state.sketchBaselines)
        let motion = ModelSketchMotion(
            rotation: simd_quatd(angle: radians, axis: direction), pivot: point)
        switch transformedModelSketches(motion, baselines: state.sketchBaselines, copy: copyOnDrag) {
        case let .sketches(updated, added):
            session.preview { document in
                for (id, sketch) in updated {
                    if let index = document.sketches.firstIndex(where: { $0.id == id }) {
                        document.sketches[index] = sketch
                    }
                }
                for sketch in added { document.sketches.append(sketch) }
            }
        case .refused(let reason):
            showNotice(reason)
        }
    }

    /// Drag while the axis is set scrubs the angle in 5° steps.
    func beginRotateAxisDrag() -> Bool {
        guard let state = rotateAxisState, state.hasAxis else { return false }
        rotateDragStartDegrees = state.angleDegrees
        return true
    }

    func updateRotateAxisDrag(screenDeltaWorld: Double) {
        guard rotateAxisState?.hasAxis == true else { return }
        let raw = rotateDragStartDegrees + screenDeltaWorld * Self.revolveDegreesPerWorldUnit
        setRotateAngle(GridScale.snapRotation(raw, snapToGrid: AppSettings.shared.snapToGrid))
    }

    func commitRotateAxis() {
        guard let state = rotateAxisState,
              let point = state.axisPoint,
              let direction = state.axisDirection,
              abs(state.angleDegrees) > 1e-9
        else {
            cancelRotateAxis()
            return
        }
        let radians: Double = state.angleDegrees * Double.pi / 180
        if let baseline = state.planeBaseline {
            let after = session.document.planes.first(where: { $0.id == baseline.id }) ?? baseline
            session.preview { document in
                if let index = document.planes.firstIndex(where: { $0.id == baseline.id }) {
                    document.planes[index] = baseline
                }
            }
            rotateAxisState = nil
            mode = .idle
            selectedPlaneID = baseline.id
            if after != baseline {
                session.perform(UpdateConstructionPlaneCommand(
                    title: L("Rotate"), id: baseline.id, before: baseline, after: after))
                session.save()
            }
            return
        }
        if !state.sketchBaselines.isEmpty {
            commitRotateAxisSketches(state, point: point, direction: direction, radians: radians)
            return
        }
        var after = [BodyID: Transform3D]()
        for (id, original) in state.before {
            after[id] = original.rotated(
                byRadians: radians, aboutAxisThrough: point, direction: direction
            )
        }
        rotateAxisState = nil
        commitTransforms(title: L("Rotate"), before: state.before, after: after)
        mode = .idle
        session.save()
    }

    /// Commit a sketch-entity rotation: one undo step titled "Rotate".
    func commitRotateAxisSketches(
        _ state: RotateAxisState, point: SIMD3<Double>, direction: SIMD3<Double>, radians: Double
    ) {
        // The preview mutated the sketches in place; put the baselines back
        // so the command's before/after are the truth and undo lands home.
        restoreModelSketchBaselines(state.sketchBaselines)
        rotateAxisState = nil
        mode = .idle
        let motion = ModelSketchMotion(
            rotation: simd_quatd(angle: radians, axis: direction), pivot: point)
        let copy = copyOnDrag
        // The badge ends with the tool, refused or not (a refusal leaves no
        // tool to show it, and the next drag would copy unseen).
        copyOnDrag = false
        switch transformedModelSketches(motion, baselines: state.sketchBaselines, copy: copy) {
        case let .sketches(updated, added):
            commitModelSketchTransform(updated: updated, added: added,
                                       baselines: state.sketchBaselines,
                                       title: copy ? L("Copy") : L("Rotate"), copy: copy)
        case .refused(let reason):
            modelSketchSplitIdentities.removeAll()
            showNotice(reason)
        }
        session.save()
    }

    /// Tap while rotating: with no axis yet, a sketch LINE sets it; with the
    /// axis set, tapping empty space commits (the shared grid convention).
    /// A rotation of sketch edges keeps re-picking: a tap on another line
    /// there moves the axis.
    func handleRotateAxisTap(ray: Ray) {
        guard let state = rotateAxisState else {
            mode = .idle
            return
        }
        if !state.sketchBaselines.isEmpty {
            repickSketchRotateAxis(state, ray: ray)
            return
        }
        if state.hasAxis {
            commitRotateAxis()
            return
        }
        guard let hit = nearestSketchLine(to: ray) else { return }
        let a = hit.plane.toWorld(hit.a)
        let direction = hit.plane.toWorld(hit.b) - a
        guard simd_length(direction) > 1e-9 else { return }
        var updated = state
        updated.axisPoint = a
        updated.axisDirection = simd_normalize(direction)
        rotateAxisState = updated
    }

    /// Sketch-edge rotation: a tap on a line moves the axis there, hit-tested
    /// against where the lines were BEFORE the preview turned them. Picking
    /// one of the rotating lines swaps it with the old axis line, which joins
    /// the moved set. A tap off every line commits.
    func repickSketchRotateAxis(_ state: RotateAxisState, ray: Ray) {
        let baselineByID = Dictionary(state.sketchBaselines.map { ($0.sketch.id, $0.sketch) },
                                      uniquingKeysWith: { a, _ in a })
        // The preview's split-off copies reuse the moved ids at their turned
        // position: never pick from them.
        let previewIDs = Set(modelSketchSplitIdentities.values.map(\.id))
        let sketches = session.document.sketches
            .filter { !previewIDs.contains($0.id) }
            .map { baselineByID[$0.id] ?? $0 }
        guard let hit = nearestSketchLine(to: ray, in: sketches) else {
            if state.hasAxis { commitRotateAxis() }
            return
        }
        let a = hit.plane.toWorld(hit.a)
        let direction = hit.plane.toWorld(hit.b) - a
        guard simd_length(direction) > 1e-9 else { return }
        var updated = state
        if hit.id != state.axisEntityID {
            // Every pick but the axis turns: the new axis leaves the moved
            // set and the old axis line, wherever the new one is, joins it.
            for index in updated.sketchBaselines.indices {
                updated.sketchBaselines[index].ids.remove(hit.id)
                if let old = state.axisEntityID,
                   updated.sketchBaselines[index].sketch.entities.contains(where: { $0.id == old }) {
                    updated.sketchBaselines[index].ids.insert(old)
                }
            }
            // The axis was the only thing left to turn: keep the old axis.
            guard updated.sketchBaselines.contains(where: { !$0.ids.isEmpty }) else { return }
        }
        updated.axisPoint = a
        updated.axisDirection = simd_normalize(direction)
        updated.axisEntityID = hit.id
        rotateAxisState = updated
        applyRotateAxisPreview()
    }

    /// Nearest LINE entity under the ray across visible sketches.
    func nearestSketchLine(
        to ray: Ray, in sketches: [Sketch]? = nil
    ) -> (id: UUID, a: SIMD2<Double>, b: SIMD2<Double>, plane: SketchPlane)? {
        let tolerance = SketchHitTester.screenPickTolerance(worldUnitsPerPoint: worldPerPoint)
        var best: (id: UUID, a: SIMD2<Double>, b: SIMD2<Double>, plane: SketchPlane, distance: Double)?
        for sketch in sketches ?? session.document.sketches where !sketch.isHidden {
            guard let local = localPoint(of: ray, on: sketch.plane) else { continue }
            for entity in sketch.entities {
                guard case .line(let id, let a, let b) = entity else { continue }
                let d = Self.distanceToSegment(local, a: a, b: b)
                if d <= tolerance, best == nil || d < best!.distance {
                    best = (id, a, b, sketch.plane, d)
                }
            }
        }
        return best.map { ($0.id, $0.a, $0.b, $0.plane) }
    }

    func beginTranslatePick() {
        if selection.isEmpty, let plane = selectedPlane {
            let planeID = plane.id
            cancelTransientPicks()
            cancelTool()
            translatePlaneID = planeID
            axisEntryPart = nil
            scaleEntryActive = false
            transformPickPoints = []
            mode = .translating
            return
        }
        guard !selection.isEmpty else { return }
        cancelTransientPicks()
        cancelTool()
        axisEntryPart = nil
        scaleEntryActive = false
        transformPickPoints = []
        mode = .translating
    }

    func cancelTranslate() {
        let restorePlaneID = translatePlaneID
        translatePlaneID = nil
        transformPickPoints = []
        if case .translating = mode {
            mode = .idle
            if let restorePlaneID { selectedPlaneID = restorePlaneID }
        }
    }

    /// Transform-menu **Move**. On a selected FACE it arms the move gizmo that
    /// shears the solid (keeping the face context — a plain face selection shows
    /// only the extrude arrow until Move is chosen). On any other selection it
    /// falls back to the point-to-point Translate.
    func beginMoveTool() {
        // Sketch entities in model mode show the Move/Rotate gizmo (QA-24);
        // the menu entry arms it (and drops a sketch rotation in flight).
        if selection.isEmpty, canTransformModelSketches {
            if rotateAxisState?.sketchBaselines.isEmpty == false { cancelRotateAxis() }
            axisEntryPart = nil
            scaleEntryActive = false
            modelSketchMoveToolArmed = hasModelSketchSelection
            return
        }
        // A curved face has no plane to shear along. Say so rather than silently
        // falling through to the whole-BODY translate, which is a different edit
        // than the one the user asked for.
        if selectionIsCurvedFace {
            showNotice(L("Move needs a flat face — this one is curved"))
            return
        }
        // A reopened offset step never turns into a face move.
        if isEditingOffsetFaceStep { return }
        if case .faceSelected = mode {
            axisEntryPart = nil
            scaleEntryActive = false
            faceScaleActive = false
            faceRotateActive = false
            faceMoveActive = true
            return
        }
        beginTranslatePick()
    }

    func cancelMoveTool() {
        if faceMoveActive {
            faceMoveActive = false
            return
        }
        // Like cancelling the body Move tool: the tool and its selection go.
        if modelSketchMoveToolArmed {
            modelSketchMoveToolArmed = false
            selectedSketchEntityIDs = []
            return
        }
        cancelTranslate()
    }

    /// Transform-menu **Scale**. On a selected FACE it arms the scale gizmo that
    /// tapers the solid (scaling the face about its centre); on any other
    /// selection it falls back to the numeric scale-factor entry.
    func beginScaleTool() {
        if isEditingOffsetFaceStep { return }
        if selectionIsCurvedFace {
            showNotice(L("Scale needs a flat face — this one is curved"))
            return
        }
        if case .faceSelected = mode {
            axisEntryPart = nil
            scaleEntryActive = false
            faceMoveActive = false
            faceRotateActive = false
            faceScaleActive = true
            return
        }
        beginScaleEntry()
    }

    func cancelScaleTool() {
        if faceScaleActive {
            faceScaleActive = false
            return
        }
        cancelScaleEntry()
    }

    /// Transform-menu **Rotate**. On a selected FACE it arms the rotation rings
    /// so a ring drag rotates the face about its centre (tilt/twist the solid);
    /// on any other selection it falls back to the axis-pick body rotate.
    func beginRotateTool() {
        if isEditingOffsetFaceStep { return }
        if selectionIsCurvedFace {
            showNotice(L("Rotate needs a flat face — this one is curved"))
            return
        }
        if case .faceSelected = mode {
            axisEntryPart = nil
            scaleEntryActive = false
            faceMoveActive = false
            faceScaleActive = false
            faceRotateActive = true
            return
        }
        if selection.isEmpty, hasModelSketchSelection {
            beginModelSketchRotate()
            return
        }
        beginRotateAxisPick()
    }

    /// Rotate Around Axis on the sketch entities picked in model mode. An axis
    /// among the picks (see `rotationAxisChoice`) is used with the rest as
    /// targets; otherwise the tool opens with no axis and every pick as a
    /// target, waiting for a sketch-line tap or a world-axis button.
    func beginModelSketchRotate() {
        let targets = modelSketchSelection
        guard !targets.isEmpty else { return }
        modelSketchCopyIDs.removeAll() // fresh copy ids for each rotation
        cancelTransientPicks()
        axisEntryPart = nil
        scaleEntryActive = false
        modelSketchMoveToolArmed = false
        rotateAxisState = Self.sketchRotateState(for: targets, order: selectedSketchEntityOrder)
        mode = .rotatingAroundAxis
    }

    /// Rotate state for sketch picks. Picks that form a line (axis) plus other
    /// edges that can turn about it start with that axis set; whole closed
    /// shapes, or picks with no usable line, start with no axis.
    static func sketchRotateState(
        for targets: [(sketch: Sketch, ids: Set<UUID>)], order: [UUID]
    ) -> RotateAxisState {
        var state = RotateAxisState(before: [:])
        state.sketchBaselines = targets
        guard targets.count == 1, let (sketch, picked) = targets.first,
              !selectionIsWholeClosedShapes(picked, in: sketch) else { return state }
        let ordered = order.filter { picked.contains($0) }
            + sketch.entities.map(\.id).filter { picked.contains($0) && !order.contains($0) }
        guard let (axisID, remainder) = rotationAxisChoice(order: ordered, in: sketch),
              case let .line(_, a, b)? = sketch.entities.first(where: { $0.id == axisID })
        else { return state }
        let start = sketch.plane.toWorld(a)
        let direction = sketch.plane.toWorld(b) - start
        guard simd_length(direction) > 1e-9 else { return state }
        state.axisPoint = start
        state.axisDirection = simd_normalize(direction)
        state.sketchBaselines = [(sketch, remainder)]
        state.axisEntityID = axisID
        return state
    }

    func cancelRotateTool() {
        if faceRotateActive {
            faceRotateActive = false
            return
        }
        cancelRotateAxis()
    }

    func beginAlignPick() {
        guard session.document.bodies.count >= 2 else { return }
        cancelTransientPicks()
        cancelTool()
        axisEntryPart = nil
        scaleEntryActive = false
        transformPickPoints = []
        alignSourceBody = nil
        selection.removeAll()
        mode = .aligning
    }

    func cancelAlign() {
        transformPickPoints = []
        alignSourceBody = nil
        if case .aligning = mode {
            mode = .idle
        }
    }

    /// Cancel every transient pick/preview mode (rotate-around-axis preview,
    /// translate/align picks, pattern bar, split/boolean cutter picks). Each
    /// cancel is a no-op outside its own mode, so this is safe to call from
    /// any surface that takes over — palette tools, the Items panel, measure,
    /// sketching, import. Notably reverts the rotate preview, which mutates
    /// transforms outside the undo stack until committed.
    func cancelTransientPicks(keepingBooleanTool: Bool = false) {
        cancelSymmetryAxisPick()
        // A step open from History ends with whatever starts next: its faces
        // and bodies are those from before the step, not the ones on screen.
        if toolContext?.stepEdit != nil { cancelTool() }
        cancelBodyStepEdit()
        cancelRotateAxis()
        cancelTranslate()
        cancelAlign()
        cancelPattern()
        cancelSplitCutterPick()
        if !keepingBooleanTool { cancelBooleanPicking() }
        cancelFeatureBodyPick()
        cancelFeatureFacePick()
        cancelFeatureProfilePick()
        cancelSectionPlanePick()
        cancelImagePlanePick()
        resetBlendState()
        resetShellState()
        resetDeleteFaceState()
        resetReplaceFaceState()
        resetSketchOffsetState()
        resetAxisState()
        resetPlaneState()
        pendingCreateTool = nil
        // Numeric-entry armed state must die with the mode that armed it: a
        // stale `scaleEntryActive` would make the next empty-space tap commit
        // a stray scale from inside an unrelated pick (2026-08-25 review, S3).
        scaleEntryActive = false
        axisEntryPart = nil
    }

    /// Translate: first tap picks the source snap point, second the
    /// destination; the selection shifts by the exact delta.
    func handleTranslateTap(ray: Ray) {
        guard let point = translateSnapPoint(to: ray) else { return }
        if transformPickPoints.isEmpty {
            transformPickPoints = [point]
            return
        }
        let delta = point - transformPickPoints[0]
        transformPickPoints = []
        if selection.isEmpty, let id = translatePlaneID,
           let before = session.document.planes.first(where: { $0.id == id }) {
            translatePlaneID = nil
            mode = .idle
            selectedPlaneID = id
            guard simd_length(delta) > 1e-9 else { return }
            var after = before
            after.plane.origin += delta
            session.perform(UpdateConstructionPlaneCommand(
                title: L("Translate"), id: id, before: before, after: after))
            session.save()
            return
        }
        guard simd_length(delta) > 1e-9 else {
            mode = .idle
            return
        }
        var before = [BodyID: Transform3D]()
        var after = [BodyID: Transform3D]()
        for id in selection {
            guard let body = session.document.body(with: id) else { continue }
            before[id] = body.transform
            var transform = body.transform
            transform.translation += delta
            after[id] = transform
        }
        guard !after.isEmpty else {
            mode = .idle
            return
        }
        commitTransforms(title: L("Translate"), before: before, after: after)
        if selection.count == 1, let id = selection.first {
            mode = .selected(id)
        } else {
            mode = .idle
        }
        session.save()
    }

    /// Snap for Translate picks: notable points (vertices, sketch points)
    /// first, then the ground-plane grid.
    func translateSnapPoint(to ray: Ray) -> SIMD3<Double>? {
        if let notable = nearestNotablePoint(to: ray) { return notable }
        guard let t = ray.intersect(planePoint: .zero, planeNormal: SIMD3(0, 1, 0)) else {
            return nil
        }
        let world = ray.point(at: t)
        let g = gridSpacingMM
        return SIMD3(GridScale.snap(Double(world.x), step: g), 0,
                     GridScale.snap(Double(world.z), step: g))
    }

    /// Align: tap a snap point on the body that moves, then the destination
    /// point on another body; the first body translates so they coincide.
    func handleAlignTap(ray: Ray) {
        if alignSourceBody == nil {
            guard let hit = nearestBodyVertex(to: ray) else { return }
            alignSourceBody = hit.bodyID
            transformPickPoints = [hit.point]
            return
        }
        guard let source = alignSourceBody,
              let anchor = transformPickPoints.first,
              let body = session.document.body(with: source)
        else {
            cancelAlign()
            return
        }
        guard let hit = nearestBodyVertex(to: ray, excluding: source) else { return }
        transformPickPoints = []
        alignSourceBody = nil
        let delta = hit.point - anchor
        guard simd_length(delta) > 1e-9 else {
            mode = .idle
            return
        }
        var transform = body.transform
        transform.translation += delta
        commitTransforms(title: L("Align"), before: [source: body.transform], after: [source: transform])
        deselectAfterModification()
        session.save()
    }

    /// Nearest render vertex across visible bodies, with its owner
    /// (Align's purple snap points, v1).
    func nearestBodyVertex(
        to ray: Ray, excluding: BodyID? = nil
    ) -> (point: SIMD3<Double>, bodyID: BodyID)? {
        let tolerance = max(0.5, 30 * worldPerPoint)
        var best: (point: SIMD3<Double>, bodyID: BodyID, distance: Double)?
        for body in session.document.bodies
        where !body.isHidden && body.id != excluding {
            for position in body.render.positions {
                let p = body.transform.applying(to: SIMD3<Double>(position))
                let pf = SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z))
                let t = simd_dot(pf - ray.origin, ray.direction)
                guard t > 0 else { continue }
                let d = Double(simd_length(pf - ray.point(at: t)))
                if d <= tolerance, best == nil || d < best!.distance {
                    best = (p, body.id, d)
                }
            }
        }
        return best.map { ($0.point, $0.bodyID) }
    }

    /// Mirror ▸ Pick a Face or Plane…: show the plane tiles; the next tap on
    /// a tile, a construction plane or a planar face is the mirror plane.
    func beginMirrorPlanePick() {
        // Read the sketch or plane target BEFORE cancelTool clears the selection.
        let sketchTarget = selection.isEmpty ? modelSketchMirrorTarget : nil
        let planeTarget = (selection.isEmpty && sketchTarget == nil) ? selectedPlane?.id : nil
        guard !selection.isEmpty || sketchTarget != nil || planeTarget != nil else { return }
        cancelTransientPicks()
        cancelTool()
        mirrorTargets = selection
        mirrorSketchTarget = sketchTarget
        mirrorPlaneTargetID = planeTarget
        mode = .pickingMirrorPlane
    }

    /// The Mirror button: with bodies or sketch shapes selected, straight to
    /// the plane pick; with nothing selected, first ask what to mirror.
    func beginMirror() {
        if canMirrorFromModelView {
            beginMirrorPlanePick()
        } else {
            beginMirrorSourcePick()
        }
    }

    /// Step one of a Mirror started with nothing selected.
    func beginMirrorSourcePick() {
        cancelTransientPicks()
        cancelTool()
        selection = []
        mirrorTargets = []
        mirrorSketchTarget = nil
        mode = .pickingMirrorSource
    }

    func cancelMirrorSourcePick() {
        guard case .pickingMirrorSource = mode else { return }
        mode = .idle
    }

    /// Tap routing while Mirror asks what to mirror: the smallest thing
    /// under the tap. A sketch shape drawn on a body's face lies at the
    /// face's depth, so it wins any near-tie with the body — otherwise the
    /// body would always take it. A miss keeps the pick armed.
    func handleMirrorSourcePick(ray: Ray) {
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        let shapeHit = profileHit(ray: ray).flatMap { $0.profile.sourceEntityIDs.isEmpty ? nil : $0 }
        let shapeWins: Bool = {
            guard let shapeHit else { return false }
            guard let bodyHit else { return true }
            let tolerance = max(Float(0.05), bodyHit.distance * 1e-3)
            return shapeHit.distance <= bodyHit.distance + tolerance
        }()
        if !shapeWins, let bodyHit {
            mirrorTargets = [bodyHit.bodyID]
            mirrorSketchTarget = nil
            selection = [bodyHit.bodyID]
        } else if let shapeHit {
            mirrorTargets = []
            mirrorSketchTarget = (shapeHit.sketchID, shapeHit.profile.sourceEntityIDs)
            // Highlight the picked shape while the plane is chosen.
            selectedSketchEntityIDs = shapeHit.profile.sourceEntityIDs
        } else {
            return
        }
        mode = .pickingMirrorPlane
    }

    /// Cancel on that pill.
    func cancelPlanePickPrompt() {
        cancelSectionPlanePick()
        cancelMirrorPlanePick()
        cancelMirrorSourcePick()
    }

    func cancelMirrorPlanePick() {
        guard case .pickingMirrorPlane = mode else { return }
        let restorePlaneID = mirrorPlaneTargetID
        selection = mirrorTargets
        mirrorTargets = []
        mirrorSketchTarget = nil
        mirrorPlaneTargetID = nil
        updateModeForSelection()
        if selection.isEmpty, let restorePlaneID { selectedPlaneID = restorePlaneID }
    }

    /// Tap routing while Mirror waits for its plane: a world or construction
    /// plane tile, or a planar face — the same picks as Section View.
    func handleMirrorPlanePick(ray: Ray) {
        let tiles = worldPlaneTiles + constructionPlaneTiles
        let tileHit = PlanePicking.pick(ray: ray, tiles: tiles)
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        let picked: SketchPlane?
        // The tiles are drawn over the model here, so they win the tap.
        if let tileHit {
            picked = tileHit.tile.plane
        } else if let bodyHit {
            picked = worldFacePlane(bodyID: bodyHit.bodyID, triangleIndex: bodyHit.triangleIndex)
        } else {
            picked = nil
        }
        // A miss, or a curved face, keeps the picker armed (Cancel leaves).
        guard let plane = picked else { return }
        if let target = mirrorSketchTarget {
            mirrorSketchTarget = nil
            mirrorTargets = []
            mode = .idle
            mirrorSketchShapes(target, across: plane)
            return
        }
        selection = mirrorTargets
        mirrorTargets = []
        mode = .idle
        mirrorSelection(across: plane)
    }

    /// Mirror every selected body across `plane` into new bodies (one undo
    /// step for multi-selections, plan §B13). With Keep Originals off the
    /// sources are removed in the same step, so the bodies "flip over".
    func mirrorSelection(across plane: SketchPlane) {
        // No bodies but sketch shapes picked in the model view: mirror those.
        if selection.isEmpty, let target = modelSketchMirrorTarget {
            mirrorSketchShapes(target, across: plane)
            return
        }
        // No bodies or sketch shapes: mirror the selected construction plane.
        if selection.isEmpty {
            let targetID = mirrorPlaneTargetID ?? selectedPlane?.id
            mirrorPlaneTargetID = nil
            guard let targetID,
                  let before = session.document.planes.first(where: { $0.id == targetID })
            else {
                mode = .idle
                return
            }
            let n = simd_normalize(plane.normal)
            func reflectPoint(_ p: SIMD3<Double>) -> SIMD3<Double> {
                p - 2 * simd_dot(p - plane.origin, n) * n
            }
            func reflectVector(_ v: SIMD3<Double>) -> SIMD3<Double> {
                v - 2 * simd_dot(v, n) * n
            }
            let rOrigin = reflectPoint(before.plane.origin)
            let rX = simd_normalize(reflectVector(before.plane.xAxis))
            let rN = simd_normalize(reflectVector(simd_normalize(before.plane.normal)))
            let rY = simd_normalize(simd_cross(rN, rX))
            let reflected = SketchPlane(origin: rOrigin, xAxis: rX, yAxis: rY)
            mode = .idle
            if mirrorKeepsOriginals {
                let copy = ConstructionPlane(plane: reflected, size: before.size)
                session.perform(AddConstructionPlaneCommand(plane: copy, title: L("Mirror")))
                selectedPlaneID = copy.id
            } else {
                var after = before
                after.plane = reflected
                session.perform(UpdateConstructionPlaneCommand(
                    title: L("Mirror"), id: before.id, before: before, after: after))
                selectedPlaneID = before.id
            }
            session.save()
            return
        }
        cancelTransientPicks()
        guard !selection.isEmpty else { return }
        let keepOriginals = mirrorKeepsOriginals
        let sources = selection
        let n = simd_normalize(plane.normal)
        var document = session.document // local: unique names as we go
        var commands: [DocumentCommand] = []
        var ids: Set<BodyID> = []
        for id in selection {
            guard let body = session.document.body(with: id) else { continue }
            let world = body.euclidMesh().transformed(by: body.transform.euclid)
            let mirrored = KernelOps.mirror(mesh: world, across: plane)
            guard !mirrored.polygons.isEmpty else { continue }
            // Pivot of the copy: the original pivot reflected across the plane.
            let t = body.transform.translation
            let pivot = t - 2 * simd_dot(t - plane.origin, n) * n
            var transform = Transform3D.identity
            transform.translation = pivot
            let localMesh = mirrored.translated(by: Vector(-pivot.x, -pivot.y, -pivot.z))
            var copy = Body(
                name: document.uniqueBodyName(base: body.name),
                transform: transform,
                primitive: nil,
                euclidMesh: localMesh,
                revision: body.meshRevision
            )
            // Reflect the solid the same way the mesh was: bake the source's
            // transform in, mirror in world space, then bring it back into the
            // copy's own local space — the copy's placement is the reflected
            // pivot, so the brep must not carry that translation itself.
            if OCCTKernel.useOCCTAsSourceOfTruth, let sourceBrep = body.brep,
               let placed = OCCTKernel.transformed(sourceBrep, by: body.transform),
               let reflected = OCCTKernel.mirrored(placed, origin: plane.origin, normal: n) {
                var toLocal = Transform3D.identity
                toLocal.translation = -pivot
                copy.brep = OCCTKernel.transformed(reflected, by: toLocal)
            }
            document.bodies.append(copy) // keeps the next name unique
            commands.append(AddBodyCommand(body: copy, title: L("Mirror")))
            // Phase D: record a `.mirror` history node for a feature-owned source
            // so the reflected copy rebuilds associatively. Bundled into the same
            // command list (one CompositeCommand) so a single undo drops the copy
            // and its node together. Non-feature sources (import/seed) can't be
            // replayed, so they're mirrored geometry-only.
            if let owner = featureNode(owning: id) {
                let mirrorNode = FeatureNode(
                    name: L("Mirror"),
                    kind: .mirror(
                        body: BodyRef(producer: owner.id, bodyID: id),
                        plane: PlaneRef(source: .explicit(plane)),
                        keepOriginal: keepOriginals
                    ),
                    outputBodyIDs: [copy.id]
                )
                commands.append(AppendFeatureCommand(node: mirrorNode))
            }
            ids.insert(copy.id)
        }
        guard !commands.isEmpty else {
            reportFailure(L("Mirror produced no geometry."))
            return
        }
        if !keepOriginals {
            // Same undo step: one Undo puts the originals back and drops the
            // copies. The history node above also says keepOriginal: false,
            // so a rebuild removes the source again rather than reviving it.
            commands.append(DeleteBodiesCommand(ids: sources, document: session.document))
        }
        session.perform(commands.count == 1
            ? commands[0]
            : CompositeCommand(title: L("Mirror"), commands: commands))
        selection = ids
        updateModeForSelection()
        session.save()
    }

    /// Mirror the current selection across the selected construction plane.
    func mirrorSelectionAcrossSelectedPlane() {
        guard let plane = selectedPlane else { return }
        let sketchPlane = plane.plane
        selectedPlaneID = nil
        mirrorSelection(across: sketchPlane)
    }

    /// "Split" in the palette: splits immediately when a construction plane
    /// is also selected, otherwise waits for a cutter tap.
    func beginSplitCutterPick() {
        if selection.isEmpty, let plane = selectedPlane {
            let visible = session.document.bodies.filter { !$0.isHidden }
            if visible.count == 1, let body = visible.first {
                selectedPlaneID = nil
                cancelTransientPicks()
                cancelTool()
                let world = body.euclidMesh().transformed(by: body.transform.euclid)
                let halves = KernelOps.split(body: world, byPlane: plane.plane)
                performSplit(of: body, halves: (halves.kept, halves.other))
            } else {
                showNotice(L("Select a body along with the plane to split it."))
            }
            return
        }
        guard selection.count == 1, let target = selection.first,
              let body = session.document.body(with: target)
        else { return }
        if let plane = selectedPlane {
            selectedPlaneID = nil
            cancelTransientPicks()
            cancelTool()
            let world = body.euclidMesh().transformed(by: body.transform.euclid)
            let halves = KernelOps.split(body: world, byPlane: plane.plane)
            performSplit(of: body, halves: (halves.kept, halves.other))
            return
        }
        cancelTransientPicks()
        cancelTool()
        mode = .pickingSplitCutter(target: target)
    }

    func cancelSplitCutterPick() {
        if case .pickingSplitCutter = mode {
            mode = .idle
        }
    }
}
