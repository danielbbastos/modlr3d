//
//  EditorViewModel+MeasureAndInfo.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Measure, pins, shift-click two faces, placed point, selection info bar.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    func refreshMeasureRows() {
        let items: [MeasureItem]
        if measureType == .object {
            items = measureItems
        } else {
            guard measurePoints.count == measureType.pointCount else {
                measureRows = []
                return
            }
            items = measurePoints.map { MeasureItem.point($0) }
        }
        measureRows = MeasureQuery.rows(for: items, deltas: measureDeltas, avoiding: pinnedSpans)
        if let highlighted = highlightedMeasureRow, !measureRows.contains(where: { $0.kind == highlighted }) {
            highlightedMeasureRow = nil
        }
    }

    func clearMeasurePicks() {
        measurePointOwners.removeAll()
        measurePoints.removeAll()
        measureItems.removeAll()
        highlightedMeasureRow = nil
        highlightedPinID = nil
        measureHintBodyID = nil
        measureHintFaceCenter = nil
    }

    /// Measure ▸ Pin: keep this row in the model as an annotation.
    func pinMeasurement(_ row: MeasureRow) {
        session.perform(PinMeasurementCommand(measurement: pinnedMeasurement(for: row)))
        session.save()
    }

    /// Pin the first reading (keyboard / agent shortcut for the panel's
    /// first Pin button).
    func pinCurrentMeasurement() {
        guard let row = measureRows.first else { return }
        pinMeasurement(row)
    }

    /// A row as a pin that knows what it measured (`PinSource`), so it
    /// measures again when the model changes.
    func pinnedMeasurement(for row: MeasureRow) -> PinnedMeasurement {
        let sources: [PinSource]?
        if measureType == .object {
            let items = measureItems.filter { row.refs.contains($0.ref) }
            let named = items.compactMap(pinSource(for:))
            sources = named.count == items.count && !named.isEmpty ? named : nil
        } else {
            sources = measurePoints.enumerated().map { i, p in
                guard i < measurePointOwners.count, let owner = measurePointOwners[i],
                      let body = session.document.body(with: owner) else { return .point(p) }
                return .bodyPoint(body: owner.raw, local: Self.local(p, in: body))
            }
        }
        return PinnedMeasurement(row: row, anchor: measureAnchor, sources: sources)
    }

    func pinSource(for item: MeasureItem) -> PinSource? {
        switch item.ref {
        case .point:
            return item.anchor.map(PinSource.point)
        case .body(let id):
            return .body(id.raw)
        case .face(let id, _), .edge(let id, _):
            guard let body = session.document.body(with: id), let anchor = item.anchor else { return nil }
            let local = Self.local(anchor, in: body)
            if case .face = item.ref { return .face(body: id.raw, local: local) }
            return .edge(body: id.raw, local: local)
        case .sketchEntity(let sketch, let entity):
            return .sketchEntity(sketch: sketch.raw, entity: entity)
        }
    }

    static func local(_ world: SIMD3<Double>, in body: Body) -> SIMD3<Double> {
        let m = simd_inverse(body.transform.matrix) * SIMD4(world, 1)
        return SIMD3(m.x, m.y, m.z)
    }

    func livePin(_ pin: PinnedMeasurement) -> LivePin {
        let count = session.changeCount
        if livePinLayout?.changeCount != count { layOutPins() }
        return livePinLayout?.pins[pin.id] ?? LivePin(pin: pin, items: [])
    }

    func layOutPins() {
        var laidOut: [UUID: LivePin] = [:]
        var drawn: [[SIMD3<Double>]] = []
        for pin in session.document.pinnedMeasurements {
            let live = measureAgain(pin, avoiding: drawn) ?? LivePin(pin: pin, items: [])
            laidOut[pin.id] = live
            if live.pin.points.count == 2 { drawn.append(live.pin.points) }
        }
        livePinLayout = (session.changeCount, laidOut)
    }

    func measureAgain(_ pin: PinnedMeasurement, avoiding drawn: [[SIMD3<Double>]]) -> LivePin? {
        guard let sources = pin.sources, !sources.isEmpty else { return nil }
        var items: [MeasureItem] = []
        for source in sources {
            guard let item = item(for: source) else { return nil }
            items.append(item)
        }
        var live = pin
        switch pin.kind {
        case .distance, .angle:
            let points = items.compactMap(\.anchor)
            guard points.count == pin.points.count else { return nil }
            live.points = points
        case .row:
            guard let kind = pin.rowKind.flatMap(MeasureRow.Kind.init(rawValue:)),
                  let row = MeasureQuery.rows(for: items, deltas: true, avoiding: drawn).first(where: { $0.kind == kind })
            else { return nil }
            live.storedValue = row.value
            live.points = row.points
            if row.points.isEmpty { live.anchor = items.first?.anchor ?? pin.anchor }
        }
        return LivePin(pin: live, items: items)
    }

    func item(for source: PinSource) -> MeasureItem? {
        let document = session.document
        func body(_ id: UUID) -> Body? { document.body(with: BodyID(raw: id)) }
        switch source {
        case .point(let p):
            return .point(p)
        case let .bodyPoint(id, local):
            guard let body = body(id) else { return nil }
            return .point(body.transform.applying(to: local))
        case .body(let id):
            return body(id).map { MeasureItem.body($0) }
        case let .face(id, local):
            guard let body = body(id) else { return nil }
            let kernel = body.brep.flatMap { OCCTKernel.nearestFaceIndex($0, to: local, tolerance: .greatestFiniteMagnitude) }
            return MeasureItem.face(of: body, kernelIndex: kernel, triangles: faceRegion(of: body, near: local))
        case let .edge(id, local):
            guard let body = body(id) else { return nil }
            if let brep = body.brep,
               let index = OCCTKernel.nearestEdgeIndex(brep, to: local, tolerance: .greatestFiniteMagnitude) {
                return MeasureItem.edge(of: body, kernelIndex: index, polyline: [])
            }
            let edges = EdgeTopology.selectableEdges(from: body.render)
            let p = SIMD3<Float>(local)
            guard let nearest = edges.min(by: {
                Self.pointSegmentDistance(p, $0.start, $0.end) < Self.pointSegmentDistance(p, $1.start, $1.end)
            }) else { return nil }
            let chain = EdgeTopology.smoothChain(containing: nearest, in: edges)
            let polyline = Self.orderedPolyline(chain).map { body.transform.applying(to: SIMD3<Double>($0)) }
            return MeasureItem.edge(of: body, kernelIndex: nil, polyline: polyline)
        case let .sketchEntity(sketchID, entityID):
            guard let sketch = document.sketches.first(where: { $0.id.raw == sketchID }),
                  let entity = sketch.entities.first(where: { $0.id == entityID }) else { return nil }
            return MeasureItem.sketchEntity(entity, sketchID: sketch.id, plane: sketch.plane)
        }
    }

    /// The render triangles of the face nearest a body-local point.
    func faceRegion(of body: Body, near local: SIMD3<Double>) -> [Int] {
        let mesh = body.render
        var best: (Int, Double)?
        for t in 0..<mesh.triangleCount {
            let corners = (0..<3).map { SIMD3<Double>(mesh.positions[Int(mesh.indices[t * 3 + $0])]) }
            let d = simd_length(MeasureQuery.closestOnTriangle(local, corners[0], corners[1], corners[2]) - local)
            if best == nil || d < best!.1 { best = (t, d) }
        }
        guard let seed = best?.0 else { return [] }
        if let smooth = FaceTopology.smoothRegion(in: mesh, seedTriangle: seed), smooth.isCurved { return smooth.triangles }
        return FaceTopology.planarFace(in: mesh, seedTriangle: seed)?.triangles ?? [seed]
    }

    /// True when the Shift-click measured two faces.
    func handleQuickFaceMeasure(ray: Ray) -> Bool {
        guard case .faceSelected(let selectedID) = mode, let context = toolContext,
              let selectedBody = session.document.body(with: selectedID),
              let hit = HitTester.pickBody(ray: ray, in: scene),
              let body = session.document.body(with: hit.bodyID) else { return false }
        // The selected face itself: nothing to compare.
        if hit.bodyID == selectedID, context.faceTriangles.contains(hit.triangleIndex) { return false }
        guard let second = measureFaceItem(body: body, hit: hit) else { return false }
        quickFaceMeasure = [selectedFaceMeasureItem(body: selectedBody, triangles: context.faceTriangles), second]
        return true
    }

    /// The Shift-clicked face, tinted, and the span between the two faces.
    func addQuickFaceMeasureOverlay(into scene: inout ViewportScene) {
        guard quickFaceMeasure.count == 2 else { return }
        func f(_ p: SIMD3<Double>) -> SIMD3<Float> { SIMD3(Float(p.x), Float(p.y), Float(p.z)) }
        scene.profileFills.append(SketchFillBatch(triangles: quickFaceMeasure[1].triangles.map(f),
                                                  color: SIMD4(0.0, 0.52, 1.0, 0.45)))
        if let span = quickFaceSpan, span.count == 2 {
            scene.sketchLines.append(SketchLineBatch(segments: span.map(f), color: SIMD4(1, 0.55, 0, 1)))
        }
    }

    func unpinMeasurement(_ id: UUID) {
        guard let index = session.document.pinnedMeasurements.firstIndex(where: { $0.id == id }) else { return }
        session.perform(UnpinMeasurementCommand(
            measurement: session.document.pinnedMeasurements[index], index: index))
        session.save()
    }

    func toggleMeasure() {
        if case .measuring = mode {
            exitMeasure()
            return
        }
        if case .sketching = mode { finishSketch() }
        cancelTransientPicks()
        cancelTool()
        selection.removeAll()
        clearMeasurePicks()
        mode = .measuring
    }

    func exitMeasure() {
        clearMeasurePicks()
        if case .measuring = mode {
            mode = .idle
        }
    }

    func handleMeasureTap(ray: Ray) {
        highlightedMeasureRow = nil
        highlightedPinID = nil
        if measureType == .object {
            handleObjectMeasureTap(ray: ray)
            return
        }
        guard let picked = nearestOwnedNotablePoint(to: ray) else {
            // Touch has no hover: a tap on a body shows its notable points.
            measureHintBodyID = HitTester.pickBody(ray: ray, in: scene)?.bodyID
            measureHintFaceCenter = faceCenter(under: ray)
            return
        }
        if measurePoints.count >= measureType.pointCount {
            measurePointOwners.removeAll()
            measurePoints.removeAll() // next tap restarts the measurement
        }
        measurePointOwners.append(picked.owner)
        measurePoints.append(picked.point)
    }

    /// A double-tap in Object Measurements takes the whole body.
    func handleObjectMeasureDoubleTap(ray: Ray) {
        guard let hit = HitTester.pickBody(ray: ray, in: scene),
              let body = session.document.body(with: hit.bodyID) else { return }
        // The single tap before it picked a face or edge of this body: the
        // double-tap means the body instead.
        measureItems.removeAll { item in
            switch item.ref {
            case .face(let id, _), .edge(let id, _): return id == body.id
            default: return false
            }
        }
        toggleMeasureItem(MeasureItem.body(body))
    }

    /// Object Measurements: a sketch shape in front of everything, else the
    /// edge or face of the body under the tap.
    func handleObjectMeasureTap(ray: Ray) {
        let bodyHit = HitTester.pickBody(ray: ray, in: scene)
        if let item = measureSketchItem(ray: ray, maximumDepth: bodyHit?.distance ?? .infinity) {
            toggleMeasureItem(item)
            return
        }
        guard let hit = bodyHit, let body = session.document.body(with: hit.bodyID) else { return }
        if let item = measureEdgeItem(body: body, hit: hit) ?? measureFaceItem(body: body, hit: hit) {
            toggleMeasureItem(item)
        }
    }

    func toggleMeasureItem(_ item: MeasureItem) {
        if let index = measureItems.firstIndex(where: { $0.ref == item.ref }) {
            measureItems.remove(at: index)
        } else {
            measureItems.append(item)
        }
    }

    func measureSketchItem(ray: Ray, maximumDepth: Float) -> MeasureItem? {
        guard let hit = SketchHitTester.nearestEntity(
            along: ray, in: session.document.sketches, tolerance: modelSketchPickTolerance,
            maximumDepth: maximumDepth
        ), let sketch = session.document.sketches.first(where: { sketch in
            sketch.entities.contains { $0.id == hit.entity.id }
        }) else { return nil }
        return MeasureItem.sketchEntity(hit.entity, sketchID: sketch.id, plane: sketch.plane)
    }

    /// The feature edge nearest the tap, when it lies within a finger's
    /// reach on screen; a curved rim is its whole smooth chain.
    func measureEdgeItem(body: Body, hit: PickHit) -> MeasureItem? {
        let inverse = simd_inverse(body.transform.matrixFloat)
        let local4 = inverse * SIMD4(hit.worldPoint, 1)
        let local = SIMD3<Float>(local4.x, local4.y, local4.z)
        let edges = EdgeTopology.selectableEdges(from: body.render)
        guard let nearest = edges.min(by: {
            Self.pointSegmentDistance(local, $0.start, $0.end) < Self.pointSegmentDistance(local, $1.start, $1.end)
        }) else { return nil }
        // 6 pt on screen, in the body's own units: on a thin part most of a
        // narrow face lies within a finger's width of an edge, and a wider
        // reach picked the edge when the face was meant.
        let reach = Float(6 * worldPerPoint / max(body.transform.scale, 1e-9))
        guard Self.pointSegmentDistance(local, nearest.start, nearest.end) <= reach else { return nil }
        let chain = EdgeTopology.smoothChain(containing: nearest, in: edges)
        let polyline = Self.orderedPolyline(chain).map { body.transform.applying(to: SIMD3<Double>($0)) }
        var kernelIndex: Int?
        if let brep = body.brep {
            let mid = SIMD3<Double>(nearest.midpoint)
            kernelIndex = nearest.kernelEdge ?? OCCTKernel.nearestEdgeIndex(
                brep, to: mid, tolerance: max(1e-3, Double(reach)))
        }
        return MeasureItem.edge(of: body, kernelIndex: kernelIndex, polyline: polyline)
    }

    /// The tapped face: the flat face or smooth region around the hit.
    func measureFaceItem(body: Body, hit: PickHit) -> MeasureItem? {
        let triangles: [Int]
        if let smooth = FaceTopology.smoothRegion(in: body.render, seedTriangle: hit.triangleIndex), smooth.isCurved {
            triangles = smooth.triangles
        } else if let flat = FaceTopology.planarFace(in: body.render, seedTriangle: hit.triangleIndex) {
            triangles = flat.triangles
        } else {
            triangles = [hit.triangleIndex]
        }
        var kernelIndex: Int?
        if let brep = body.brep {
            let inverse = simd_inverse(body.transform.matrix)
            let local4 = inverse * SIMD4<Double>(SIMD3<Double>(hit.worldPoint), 1)
            let local = SIMD3<Double>(local4.x, local4.y, local4.z)
            kernelIndex = OCCTKernel.nearestFaceIndex(brep, to: local, tolerance: 0.05)
        }
        return MeasureItem.face(of: body, kernelIndex: kernelIndex, triangles: triangles)
    }

    /// Chain segments end to end, in order (a rim may come back unordered).
    static func orderedPolyline(_ chain: [SelectableEdge]) -> [SIMD3<Float>] {
        guard var current = chain.first else { return [] }
        var remaining = Array(chain.dropFirst())
        var points = [current.start, current.end]
        func near(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Bool { simd_length(a - b) < 1e-4 }
        while !remaining.isEmpty {
            guard let last = points.last,
                  let i = remaining.firstIndex(where: { near($0.start, last) || near($0.end, last) })
            else { break }
            current = remaining.remove(at: i)
            points.append(near(current.start, last) ? current.end : current.start)
        }
        return points
    }

    func notablePoints(of body: Body) -> [SIMD3<Double>] {
        if let hit = notablePointCache[body.id], hit.revision == body.meshRevision, hit.transform == body.transform {
            return hit.points
        }
        let points = MeasureNotablePoints.points(of: body)
        notablePointCache[body.id] = (body.meshRevision, body.transform, points)
        return points
    }

    /// The centre of the face under the ray — a notable point of its own
    /// (spec §2.7: hovering a face offers its notable points).
    func faceCenter(under ray: Ray) -> SIMD3<Double>? {
        guard let hit = HitTester.pickBody(ray: ray, in: scene),
              let body = session.document.body(with: hit.bodyID) else { return nil }
        // Hover asks on every pointer move: one kernel lookup per face, keyed
        // by the face region's first triangle.
        let region = FaceTopology.planarFace(in: body.render, seedTriangle: hit.triangleIndex)?.triangles
            ?? FaceTopology.smoothRegion(in: body.render, seedTriangle: hit.triangleIndex)?.triangles
            ?? [hit.triangleIndex]
        let key = FaceCenterKey(body: body.id, revision: body.meshRevision,
                                transform: body.transform, triangle: region.min() ?? hit.triangleIndex)
        if let cached = faceCenterCache[key] { return cached }
        guard let item = measureFaceItem(body: body, hit: hit),
              case .surface(_, _, let centroid) = item.geometry else { return nil }
        if faceCenterCache.count > 256 { faceCenterCache.removeAll() }
        faceCenterCache[key] = centroid
        return centroid
    }

    /// The pointer moved while measuring points. True when the hints changed.
    func updateMeasureHover(ray: Ray?) -> Bool {
        guard case .measuring = mode, measureType != .object else {
            let had = measureHintBodyID != nil
            measureHintBodyID = nil
            measureHintFaceCenter = nil
            return had
        }
        let body = ray.flatMap { HitTester.pickBody(ray: $0, in: scene)?.bodyID }
        let center = ray.flatMap(faceCenter(under:))
        guard body != measureHintBodyID || center != measureHintFaceCenter else { return false }
        measureHintBodyID = body
        measureHintFaceCenter = center
        return true
    }

    /// Nearest notable point to the pick ray within a screen-ish tolerance:
    /// sketch snap points (SnapEngine), every body's corners, edge middles
    /// and circle centres, and the centre of the face under the ray.
    func nearestNotablePoint(to ray: Ray) -> SIMD3<Double>? {
        nearestOwnedNotablePoint(to: ray)?.point
    }

    /// The same, with the body the point belongs to (nil: a sketch point).
    func nearestOwnedNotablePoint(to ray: Ray) -> (point: SIMD3<Double>, owner: BodyID?)? {
        let tolerance = max(0.5, 30 * worldPerPoint)
        var best: (point: SIMD3<Double>, owner: BodyID?, distance: Double, depth: Float)?
        func consider(_ p: SIMD3<Double>, _ owner: BodyID?) {
            let pf = SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z))
            let t = simd_dot(pf - ray.origin, ray.direction)
            guard t > 0 else { return } // behind the camera
            let d = Double(simd_length(pf - ray.point(at: t)))
            guard d <= tolerance else { return }
            // Two points the ray passes equally close to (a corner straight
            // behind another): the one nearer the eye is the one in view.
            if let current = best {
                let closer = d < current.distance - 1e-6
                let tiedButNearer = abs(d - current.distance) <= 1e-6 && t < current.depth
                guard closer || tiedButNearer else { return }
            }
            best = (p, owner, d, t)
        }
        for sketch in session.document.sketches where !sketch.isHidden {
            for local in SnapEngine.snapPoints(of: sketch) {
                consider(sketch.plane.toWorld(local), nil)
            }
        }
        for body in session.document.bodies where !body.isHidden {
            for p in notablePoints(of: body) { consider(p, body.id) }
        }
        if let center = faceCenter(under: ray) {
            consider(center, HitTester.pickBody(ray: ray, in: scene)?.bodyID)
        }
        return best.map { ($0.point, $0.owner) }
    }

    /// A drag that starts on a placed point takes it. False otherwise, so
    /// the drag orbits as usual.
    func beginMeasurePointDrag(ray: Ray) -> Bool {
        guard let index = measurePointHit(ray: ray) else { return false }
        measureDragIndex = index
        return true
    }

    /// Read-only: the placed measure point under `ray`, if any.
    func measurePointHit(ray: Ray) -> Int? {
        guard case .measuring = mode, measureType != .object, !measurePoints.isEmpty else { return nil }
        let tolerance = max(0.5, 30 * worldPerPoint)
        var best: (index: Int, distance: Double)?
        for (i, p) in measurePoints.enumerated() {
            let pf = SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z))
            let t = simd_dot(pf - ray.origin, ray.direction)
            guard t > 0 else { continue }
            let d = Double(simd_length(pf - ray.point(at: t)))
            if d <= tolerance, best == nil || d < best!.distance { best = (i, d) }
        }
        return best?.index
    }

    /// The dragged point snaps to the notable point under the finger.
    func moveMeasurePointDrag(ray: Ray) -> Bool {
        guard let index = measureDragIndex, index < measurePoints.count,
              let picked = nearestOwnedNotablePoint(to: ray), picked.point != measurePoints[index] else { return false }
        if index < measurePointOwners.count { measurePointOwners[index] = picked.owner }
        measurePoints[index] = picked.point
        return true
    }

    func endMeasurePointDrag() {
        measureDragIndex = nil
    }

    /// Scene overlay for Measure: the picked items, and the spans of the
    /// readings (the highlighted one brighter).
    func addMeasureOverlay(into scene: inout ViewportScene) {
        guard case .measuring = mode else { return }
        let accent = SIMD4<Float>(0.0, 0.52, 1.0, 1)
        func f(_ p: SIMD3<Double>) -> SIMD3<Float> { SIMD3(Float(p.x), Float(p.y), Float(p.z)) }
        let orange = SIMD4<Float>(1, 0.55, 0, 1)
        // The items a highlighted reading (or pinned reading) is about are
        // drawn in orange; the other picks in the measure blue.
        let highlightedRefs = Set(measureRows.first { $0.kind == highlightedMeasureRow }?.refs ?? [])
        func draw(_ item: MeasureItem, lit: Bool) {
            switch item.geometry {
            case .curve(_, _, let polyline):
                var lines: [SIMD3<Float>] = []
                for i in polyline.indices.dropFirst() { lines += [f(polyline[i - 1]), f(polyline[i])] }
                if !lines.isEmpty { scene.sketchLines.append(SketchLineBatch(segments: lines, color: lit ? orange : accent)) }
            case .surface, .solid:
                scene.profileFills.append(SketchFillBatch(
                    triangles: item.triangles.map(f),
                    color: lit ? SIMD4(1, 0.55, 0, 0.5) : SIMD4(0.0, 0.52, 1.0, 0.45)))
            case .point:
                break
            }
        }
        for item in measureItems { draw(item, lit: highlightedRefs.contains(item.ref)) }
        if let id = highlightedPinID, let pin = session.document.pinnedMeasurements.first(where: { $0.id == id }) {
            let live = livePin(pin)
            live.items.forEach { draw($0, lit: true) }
            let segments = live.pin.segments.map(f)
            if !segments.isEmpty { scene.sketchLines.append(SketchLineBatch(segments: segments, color: orange)) }
        }
        guard measureType == .object else {
            // Notable-point hints: small crosses on the body under the pointer.
            var hints: [SIMD3<Double>] = []
            if let id = measureHintBodyID, let body = session.document.body(with: id) {
                hints = notablePoints(of: body)
            }
            if let center = measureHintFaceCenter { hints.append(center) }
            guard !hints.isEmpty else { return }
            let r = Float(max(0.06, 4 * worldPerPoint))
            var crosses: [SIMD3<Float>] = []
            for p in hints {
                let c = f(p)
                crosses += [c - SIMD3(r, 0, 0), c + SIMD3(r, 0, 0), c - SIMD3(0, r, 0), c + SIMD3(0, r, 0),
                            c - SIMD3(0, 0, r), c + SIMD3(0, 0, r)]
            }
            scene.sketchLines.append(SketchLineBatch(segments: crosses, color: SIMD4(0.45, 0.58, 0.80, 0.9)))
            return
        }
        var spans: [SIMD3<Float>] = []
        var bright: [SIMD3<Float>] = []
        for row in measureRows where row.points.count == 2 {
            let segment = [f(row.points[0]), f(row.points[1])]
            if row.kind == highlightedMeasureRow {
                bright += segment
            } else if highlightedMeasureRow == nil, row.kind == .minDistance {
                spans += segment
            }
        }
        if !spans.isEmpty { scene.sketchLines.append(SketchLineBatch(segments: spans, color: accent)) }
        if !bright.isEmpty { scene.sketchLines.append(SketchLineBatch(segments: bright, color: SIMD4(1, 0.55, 0, 1))) }
    }

    func scheduleExactMetricsWarming(for body: Body) {
        guard let brep = body.brep else { return }
        let key = "\(body.id.raw)-\(body.meshRevision)-\(ObjectIdentifier(brep))"
        guard !failedExactMetrics.contains(key),
              warmingExactMetrics.insert(key).inserted else { return }
        Task { [weak self] in
            let stored = await Task.detached(priority: .utility) {
                guard let copy = PreviewKernelGate.run({ OCCTKernel.deepCopy(brep) }) else {
                    return false
                }
                return MeasureKit.warmExactMetrics(for: body, brepCopy: copy)
            }.value
            guard let self else { return }
            self.warmingExactMetrics.remove(key)
            if stored {
                self.exactMetricsRevision &+= 1
            } else {
                if self.failedExactMetrics.count >= 512 {
                    self.failedExactMetrics.removeAll()
                }
                self.failedExactMetrics.insert(key)
            }
        }
    }

    static func formatted(_ value: Double, unit: String) -> String {
        String(format: "%.2f %@", value, unit)
    }

    static func formattedReading(_ value: Double, quantity: MeasureRow.Quantity) -> String {
        switch quantity {
        case .length: return formattedLength(value)
        case .angle: return formattedAngle(value)
        case .area: return formattedArea(value)
        case .volume: return formattedVolume(value)
        }
    }

    func infoRows(key: String, only kinds: Set<MeasureRow.Kind>,
                          items: () -> [MeasureItem]) -> [MeasurementRow] {
        if let cached = infoRowCache, cached.key == key { return cached.rows }
        let rows = MeasureQuery.rows(for: items(), deltas: false)
            .filter { kinds.contains($0.kind) }
            .map { MeasurementRow(label: $0.title, value: Self.formattedReading($0.value, quantity: $0.quantity),
                                  rank: MeasurementRow.rank(for: $0.kind)) }
        infoRowCache = (key, rows)
        return rows
    }

    /// The selected face as a Measure item, matched to its kernel face by
    /// a point on its first triangle.
    func selectedFaceMeasureItem(body: Body, triangles: [Int]) -> MeasureItem {
        var kernelIndex: Int?
        if let brep = body.brep, let first = triangles.first, first * 3 + 2 < body.render.indices.count {
            let mesh = body.render
            let corners = (0..<3).map { SIMD3<Double>(mesh.positions[Int(mesh.indices[first * 3 + $0])]) }
            let centre = (corners[0] + corners[1] + corners[2]) / 3
            kernelIndex = OCCTKernel.nearestFaceIndex(brep, to: centre, tolerance: 1)
        }
        return MeasureItem.face(of: body, kernelIndex: kernelIndex, triangles: triangles)
    }

    /// The perpendicular distance between exactly two parallel (within 0.5°)
    /// lines; nil for any other selection.
    nonisolated static func parallelLineDistance(_ entities: [SketchEntity]) -> Double? {
        guard entities.count == 2,
              case let .line(_, a1, b1) = entities[0],
              case let .line(_, a2, b2) = entities[1] else { return nil }
        let d1 = b1 - a1, d2 = b2 - a2
        let l1 = simd_length(d1), l2 = simd_length(d2)
        guard l1 > 1e-9, l2 > 1e-9 else { return nil }
        let u = d1 / l1
        let cross = abs(u.x * d2.y - u.y * d2.x) / l2
        guard cross < sin(0.5 * .pi / 180) else { return nil }
        let w = a2 - a1
        return abs(w.x * u.y - w.y * u.x)
    }

    static func formattedLength(_ mm: Double) -> String {
        let settings = AppSettings.shared
        if (settings.unit == .feet || settings.unit == .inches), settings.footInchFormat == .architectural {
            return settings.unit.architecturalString(fromMM: mm)
        }
        return settings.unit.lengthString(fromMM: mm)
    }

    /// An angle readout in View ▸ Degree Format.
    static func formattedAngle(_ degrees: Double) -> String {
        AppSettings.shared.degreeFormat.string(degrees)
    }

    static func formattedArea(_ mm2: Double) -> String {
        AppSettings.shared.unit.areaString(fromMM2: mm2)
    }

    static func formattedVolume(_ mm3: Double) -> String {
        AppSettings.shared.unit.volumeString(fromMM3: mm3)
    }
}
