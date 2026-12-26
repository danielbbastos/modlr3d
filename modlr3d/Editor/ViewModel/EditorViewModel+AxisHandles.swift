//
//  EditorViewModel+AxisHandles.swift
//  modlr3d
//
//  Construct ▸ Axis: its picks, taps, option rows and length. Through 2
//  Points takes two snap points, which can be dragged to others.
//  Perpendicular to Face at Point takes a face and a point in either order,
//  one tap on a face giving both; the point is then dragged anywhere on the
//  model and the axis keeps the face's direction. Through 2 Planes, of
//  Cylinder/Cone and Along Edge fill their slots in order; Automatic reads
//  whatever is tapped. Where points land and how they drag is shared with
//  Construct ▸ Plane, in EditorViewModel+ConstructionPoints.swift.
//

import Foundation
import simd
import Euclid

nonisolated extension EditorViewModel.AxisPick {
    var kind: ConstructionPickKind {
        switch self {
        case .edge: return .edge
        case .planarFace: return .face
        case .cylindrical: return .roundFace
        case .point: return .point
        }
    }

    var point: SIMD3<Double>? {
        if case let .point(p) = self { return p }
        return nil
    }
}

extension EditorViewModel {

    // MARK: The tool

    func beginAxisTool(_ construction: AxisConstruction = .automatic) {
        // Read the selection before the cancels below clear it.
        let seed = readConstructionSeed()
        cancelTool()
        cancelTransientPicks()
        axisConstruction = construction
        resetAxisState()
        axisLengthOverride = nil
        axisDisplayLength = Self.defaultAxisLength(for: session.document)
        if let picked = seed.axisPick(for: construction) {
            axisPicks = [picked.pick]
            axisPickSources = [picked.source]
        }
        selection.removeAll()
        mode = .pickingAxisReferences
        completeAxisSeed()
        recomputeAxisPreview()
    }

    /// A face that seeded Perpendicular to Face at Point brings its centre
    /// as the point too.
    private func completeAxisSeed() {
        guard axisConstruction == .perpendicularToFaceAtPoint, axisPickIndex(.point) == nil,
              case let .planarFace(origin, _)? = axisPicks.first else { return }
        setAxisPick(.point(origin), .point(origin, snapped: true))
        refreshConstructionHosts()
        constructionPointHost = constructionFaceHost
    }

    func cancelAxisTool() {
        resetAxisState()
        if case .pickingAxisReferences = mode { mode = .idle }
    }

    /// State only — never writes `selection` (gotcha 7).
    func resetAxisState() {
        axisPicks = []
        axisPickSources = []
        pendingAxisPreview = nil
        resetConstructionPoints()
    }

    /// Start the picks over without leaving the tool.
    func clearAxisPicks() {
        resetAxisState()
        recomputeAxisPreview()
    }

    /// Scale the default display length to the model so the axis is visible on
    /// a 3 mm part and not absurd on a 3 m one.
    static func defaultAxisLength(for document: DesignDocument) -> Double {
        var extent = 0.0
        for body in document.bodies {
            extent = max(extent, Self.worldBounds(of: body).size.length)
        }
        return extent > 1e-6 ? extent * 1.5 : 100
    }

    // MARK: Picks

    /// The index of the picked reference of `kind`.
    func axisPickIndex(_ kind: ConstructionPickKind) -> Int? {
        axisPicks.firstIndex { $0.kind == kind }
    }

    /// Puts `pick` in the slot of its kind, replacing what was there and
    /// keeping slot order.
    private func setAxisPick(_ pick: AxisPick, _ source: ConstructionSource) {
        if let index = axisPickIndex(pick.kind) {
            axisPicks[index] = pick
            axisPickSources[index] = source
        } else {
            let at = ConstructionPicker.insertionIndex(of: pick.kind, among: axisPicks.map(\.kind),
                                                       slots: axisConstruction.slots ?? [])
            axisPicks.insert(pick, at: at)
            axisPickSources.insert(source, at: at)
        }
    }

    /// Drop the picks at `indices`. Where the slots fill in any order the
    /// others always stay; otherwise all go when what is left would no
    /// longer sit in the slots in order.
    func removeAxisPicks(at indices: Set<Int>) {
        let count = min(axisPicks.count, axisPickSources.count)
        let left = axisConstruction.fillsInAnyOrder
            ? (0..<count).filter { !indices.contains($0) }
            : ConstructionPicker.remaining(slots: axisConstruction.slots, count: count, removing: indices)
        guard let kept = left, !kept.isEmpty else {
            clearAxisPicks()
            return
        }
        axisPicks = kept.map { axisPicks[$0] }
        axisPickSources = kept.map { axisPickSources[$0] }
        constructionHint = nil
        constructionPointDrag = nil
        refreshConstructionHosts()
        recomputeAxisPreview()
    }

    /// One row per slot; Automatic, which has none, a row per pick.
    var axisSlotRows: [ConstructionSlotRow] {
        guard let slots = axisConstruction.slots else {
            return axisPicks.enumerated().map { index, pick in
                ConstructionSlotRow(id: index, title: pick.kind.name, picked: pick.kind.pickedText,
                                    pickIndex: index)
            }
        }
        return Self.slotRows(slots: slots, picked: axisPicks.map(\.kind))
    }

    /// The points that can be dragged: both of Through 2 Points', and
    /// Perpendicular to Face at Point's once its face is in.
    var axisDraggablePoints: [(index: Int, position: SIMD3<Double>)] {
        switch axisConstruction {
        case .perpendicularToFaceAtPoint where axisPickIndex(.face) == nil:
            return []
        case .twoPoints, .perpendicularToFaceAtPoint:
            return axisPicks.enumerated().compactMap { index, pick in pick.point.map { (index, $0) } }
        default:
            return []
        }
    }

    /// The picked points over the snap points there are to use.
    var axisPointMarkers: [PointMarker] {
        let hints = axisConstruction == .perpendicularToFaceAtPoint ? constructionHostHints : constructionHintSnaps
        return constructionPointMarkers(hints: hints, fallback: axisPicks.compactMap(\.point))
    }

    // MARK: Taps

    /// Tap while Add Axis is armed.
    func handleAxisReferenceTap(ray: Ray) {
        switch axisConstruction {
        case .automatic: handleAutomaticAxisTap(ray: ray)
        case .twoPoints: handleTwoPointAxisTap(ray: ray)
        case .perpendicularToFaceAtPoint: handlePerpendicularAxisTap(ray: ray)
        case .twoPlanes, .cylinder, .alongEdge: handleSlotAxisTap(ray: ray)
        }
    }

    /// Through 2 Planes, of Cylinder/Cone, Along Edge: the slots in order.
    private func handleSlotAxisTap(ray: Ray) {
        guard let slots = axisConstruction.slots else { return }
        applyAxisSlotTap(ConstructionPicker.slotTap(
            slots: slots, picked: axisPickSources, tolerance: constructionPickTolerance,
            resolve: { self.resolveAxisTap($0, ray: ray) }), ray: ray)
    }

    /// Like Plane Through 3 Points: snap points only, and a tap elsewhere
    /// lights up what is there.
    private func handleTwoPointAxisTap(ray: Ray) {
        guard let hit = tappedConstructionSpot(ray: ray) else { return }
        constructionHint = nil
        applyAxisSlotTap(ConstructionPicker.slotTap(
            slots: [.point, .point], picked: axisPickSources, tolerance: constructionPickTolerance,
            resolve: { _ in (AxisPick.point(hit.point), .point(hit.point, snapped: hit.snapped)) }), ray: ray)
    }

    private func applyAxisSlotTap(_ tap: ConstructionPicker.SlotTap<AxisPick>, ray: Ray) {
        switch tap {
        case let .append(pick, source):
            axisPicks.append(pick)
            axisPickSources.append(source)
            dropParallelSecondFace()
        case let .move(index, pick, source):
            axisPicks[index] = pick
            axisPickSources[index] = source
        case let .restart(pick, source):
            axisPicks = [pick]
            axisPickSources = [source]
        case let .remove(index):
            removeAxisPicks(at: [index])
            return
        case let .miss(kind):
            // A hint, not an alert: a near miss is part of picking.
            showNotice(axisMissNotice(kind, ray: ray))
            return
        }
        recomputeAxisPreview()
    }

    /// What to say when a tap gives nothing of `kind`: what is wrong with
    /// what is there, where that is easy to tell.
    private func axisMissNotice(_ kind: ConstructionPickKind, ray: Ray) -> String {
        switch kind {
        case .face:
            return roundFaceHit(ray: ray) != nil ? L("That face is curved. Tap a flat face or a plane.")
                                                 : L("Tap a flat face or a construction plane")
        case .edge:
            let curve = constructionLineHit(.curve, ray: ray, tolerance: constructionPickTolerance,
                                            includeWorldAxes: false, hidden: .visibleFirst)
            return curve != nil ? L("That edge is curved. Tap a straight edge, line or axis.") : kind.prompt
        case .roundFace:
            return faceReferenceHit(ray: ray) != nil ? L("That face is flat. Tap a cylinder or cone.")
                                                     : L("Tap a round face — a cylinder or cone")
        case .point, .curve:
            return kind.prompt
        }
    }

    /// Two flat faces that never meet: the second is let go, with a word.
    private func dropParallelSecondFace() {
        guard axisPicks.count == 2, axisPicks.allSatisfy({ $0.kind == .face }),
              Self.deriveAxis(from: axisPicks, construction: axisConstruction, length: axisLength) == nil
        else { return }
        axisPicks.removeLast()
        axisPickSources.removeLast()
        showNotice(L("Those are parallel, so they never meet. Tap another face."))
    }

    /// The face and the point, in either order; one tap on a face gives
    /// both. With both in, a tap on the dot takes the point back, one on a
    /// snap point moves it there, one on the picked face takes the face
    /// back, and one on another face turns the axis to it.
    private func handlePerpendicularAxisTap(ray: Ray) {
        let reach = Self.constructionTapSnapReach
        switch (axisPickIndex(.face), axisPickIndex(.point)) {
        case let (nil, point):
            guard let face = faceReferenceHit(ray: ray) else {
                return showNotice(axisMissNotice(.face, ray: ray))
            }
            setAxisPick(.planarFace(origin: face.reference.origin, normal: face.reference.normal),
                        face.reference.constructionSource)
            refreshConstructionHosts()
            if point == nil {
                let hit = constructionPointHit(ray: ray, reachPoints: reach)
                moveAxisPoint(to: hit ?? ConstructionPointHit(point: face.tapped, snapped: false, host: nil))
                if hit?.host == nil { constructionPointHost = constructionFaceHost }
            }
        case (_?, nil):
            if let hit = constructionPointHit(ray: ray, reachPoints: reach) {
                moveAxisPoint(to: hit)
            } else if let onGrid = translateSnapPoint(to: ray) {
                moveAxisPoint(to: ConstructionPointHit(point: onGrid, snapped: false, host: nil))
            } else {
                return showNotice(L("Tap a corner, a sketch point, or a surface"))
            }
        case let (face?, point?):
            if pickedConstructionPoint(under: ray) != nil {
                return removeAxisPicks(at: [point])
            }
            // Another face's own snap points mean that face; a sketch point
            // counts whatever it lies on.
            if let hit = constructionPointHit(ray: ray, reachPoints: reach), hit.snapped,
               hit.host == constructionFaceHost || hit.host == constructionPointHost
                || !(hit.host?.hints.contains(hit.point) ?? false) {
                moveAxisPoint(to: hit)
            } else if let tapped = faceReferenceHit(ray: ray) {
                let source = tapped.reference.constructionSource
                if axisPickSources[face].isSame(as: source, tolerance: constructionPickTolerance) {
                    return removeAxisPicks(at: [face])
                }
                axisPicks[face] = .planarFace(origin: tapped.reference.origin, normal: tapped.reference.normal)
                axisPickSources[face] = source
                refreshConstructionHosts()
            } else {
                return showNotice(axisMissNotice(.face, ray: ray))
            }
        }
        recomputeAxisPreview()
    }

    private func moveAxisPoint(to hit: ConstructionPointHit) {
        setAxisPick(.point(hit.point), .point(hit.point, snapped: hit.snapped))
        constructionPointHost = hit.host
    }

    /// Automatic: an edge, sketch line or axis under the tap, else a round
    /// face, else a flat face or construction plane. A re-tap on a picked
    /// reference removes it; a third reference starts over.
    func handleAutomaticAxisTap(ray: Ray) {
        guard let hit = automaticAxisHit(ray: ray) else {
            showNotice(L("Tap an edge, a line, an axis, a face or a plane to define an axis."))
            return
        }
        let tolerance = constructionPickTolerance
        if let index = axisPickSources.firstIndex(where: { $0.isSame(as: hit.source, tolerance: tolerance) }) {
            removeAxisPicks(at: [index])
            return
        }
        if axisPicks.count >= axisConstruction.pickCount {
            axisPicks = [hit.pick]
            axisPickSources = [hit.source]
        } else {
            axisPicks.append(hit.pick)
            axisPickSources.append(hit.source)
            dropParallelSecondFace()
        }
        recomputeAxisPreview()
    }

    func automaticAxisHit(ray: Ray) -> (pick: AxisPick, source: ConstructionSource)? {
        // 6 pt, as Measure's edge reach: on a thin part most of a narrow face
        // lies within a finger of an edge, so a wider reach took the edge
        // when the face was meant.
        if let line = constructionLineHit(.edge, ray: ray, tolerance: 6 * worldPerPoint, includeWorldAxes: false,
                                           hidden: .allHidden),
           case let .edge(start, end, _) = line.pick {
            return (.edge(start: start, end: end), line.source)
        }
        if let round = roundFaceHit(ray: ray) { return round }
        guard let face = faceReferenceHit(ray: ray) else { return nil }
        // At the face's own centre, so the axis stands in its middle.
        return (.planarFace(origin: face.reference.origin, normal: face.reference.normal),
                face.reference.constructionSource)
    }

    /// Reads a tap as one kind of axis reference.
    func resolveAxisTap(_ kind: ConstructionPickKind, ray: Ray) -> (AxisPick, ConstructionSource)? {
        switch kind {
        case .point:
            guard let resolved = resolveConstructionTap(.point, ray: ray),
                  case let .point(p) = resolved.pick else { return nil }
            return (.point(p), resolved.source)
        case .face:
            guard let resolved = resolveConstructionTap(.face, ray: ray),
                  case let .face(origin, normal) = resolved.pick else { return nil }
            return (.planarFace(origin: origin, normal: normal), resolved.source)
        case .edge:
            guard let resolved = resolveConstructionTap(.edge, ray: ray),
                  case let .edge(start, end, _) = resolved.pick else { return nil }
            return (.edge(start: start, end: end), resolved.source)
        case .roundFace:
            return roundFaceHit(ray: ray)
        case .curve:
            return nil
        }
    }

    // MARK: Length

    /// How long the axis is drawn: Along Edge's own length, else as typed
    /// or stepped, else as suggested by the picks.
    var axisLength: Double {
        let suggested = Self.suggestedAxisLength(picks: axisPicks, construction: axisConstruction,
                                                 fallback: axisDisplayLength)
        if Self.axisUsesEdgeLength(picks: axisPicks, construction: axisConstruction) { return suggested }
        return axisLengthOverride ?? suggested
    }

    /// Along Edge, or Automatic on an edge: the axis spans the edge, so
    /// there is no length to choose.
    var axisUsesOwnLength: Bool {
        Self.axisUsesEdgeLength(picks: axisPicks, construction: axisConstruction)
    }

    func setAxisLength(_ length: Double) {
        guard length.isFinite, length >= Self.minimumAxisLength else { return }
        axisLengthOverride = length
    }

    /// One grid step, as the plane's size.
    func stepAxisLength(up: Bool) {
        setAxisLength(Self.steppedSize(axisLength, up: up, step: dragStepMM))
    }

    nonisolated static let minimumAxisLength = 0.001

    nonisolated static func axisUsesEdgeLength(picks: [AxisPick], construction: AxisConstruction) -> Bool {
        switch construction {
        case .alongEdge: return true
        case .automatic:
            if picks.count == 1, case .edge = picks[0] { return true }
            return false
        default: return false
        }
    }

    /// The length that suits the picks: a little past two points or an
    /// edge, a little past a round face; `fallback` otherwise.
    nonisolated static func suggestedAxisLength(picks: [AxisPick], construction: AxisConstruction,
                                                fallback: Double) -> Double {
        func valid(_ length: Double) -> Double { length.isFinite && length > 1e-6 ? length : fallback }
        switch construction {
        case .twoPoints:
            guard picks.count == 2, case let .point(a) = picks[0], case let .point(b) = picks[1] else {
                return fallback
            }
            return valid(1.2 * simd_length(b - a))
        case .alongEdge, .cylinder, .automatic:
            guard picks.count == 1 else { return fallback }
            switch picks[0] {
            case let .edge(start, end): return valid(1.1 * simd_length(end - start))
            case let .cylindrical(_, _, length): return valid(1.2 * length)
            case .planarFace, .point: return fallback
            }
        case .twoPlanes, .perpendicularToFaceAtPoint:
            return fallback
        }
    }

    // MARK: The axis

    func recomputeAxisPreview() {
        pendingAxisPreview = Self.deriveAxis(
            from: axisPicks, construction: axisConstruction, length: axisLength)
    }

    /// Pure derivation, so it is unit-testable without an `EditorViewModel`
    /// (gotcha 1: an in-process `ModelContainer` crashes XCTest).
    nonisolated static func deriveAxis(
        from picks: [AxisPick], construction: AxisConstruction = .automatic, length: Double
    ) -> ConstructionAxis? {
        func sized(_ axis: ConstructionAxis?) -> ConstructionAxis? {
            guard var axis else { return nil }
            axis.length = length
            return axis
        }
        switch construction {
        case .twoPoints:
            guard picks.count == 2, case let .point(a) = picks[0], case let .point(b) = picks[1]
            else { return nil }
            // Centred on the two points, like Along Edge, so it straddles them.
            return sized(ConstructionAxisKit.alongEdge(start: a, end: b))
        case .perpendicularToFaceAtPoint:
            // Through the point along the face's normal; the point need not
            // lie on the face.
            guard picks.count == 2,
                  let normal = picks.lazy.compactMap({ pick -> SIMD3<Double>? in
                      if case let .planarFace(_, n) = pick { return n }
                      return nil
                  }).first,
                  let point = picks.lazy.compactMap(\.point).first else { return nil }
            return sized(ConstructionAxisKit.perpendicular(toFaceNormal: normal, at: point))
        default:
            break
        }
        guard picks.count == construction.pickCount || construction == .automatic else { return nil }
        switch picks.count {
        case 1:
            switch picks[0] {
            case let .edge(start, end):
                return sized(ConstructionAxisKit.alongEdge(start: start, end: end))
            case let .planarFace(origin, normal):
                return sized(ConstructionAxisKit.perpendicular(toFaceNormal: normal, at: origin))
            case let .cylindrical(origin, direction, _):
                return sized(ConstructionAxis(origin: origin, direction: direction))
            case .point:
                return nil
            }
        case 2:
            guard case let .planarFace(originA, normalA) = picks[0],
                  case let .planarFace(originB, normalB) = picks[1],
                  // Mesh normals are single precision: closer to parallel
                  // than this is noise, and the line would be far away.
                  simd_length(simd_cross(simd_normalize(normalA), simd_normalize(normalB))) > 1e-4,
                  var axis = ConstructionAxisKit.intersection(
                      planeAOrigin: originA, planeANormal: normalA,
                      planeBOrigin: originB, planeBNormal: normalB)
            else { return nil }
            // Centred by the two faces, not wherever the line passes nearest
            // the world origin.
            let middle = (originA + originB) / 2
            axis.origin += axis.direction * simd_dot(middle - axis.origin, axis.direction)
            return sized(axis)
        default:
            return nil
        }
    }

    func commitAxis() {
        guard case .pickingAxisReferences = mode, var axis = pendingAxisPreview else { return }
        axis.name = session.document.uniqueAxisName()
        session.perform(AddConstructionAxisCommand(
            axis: axis,
            title: axisConstruction == .automatic ? L("Add Axis") : axisConstruction.title))
        resetAxisState()
        mode = .idle
    }
}
