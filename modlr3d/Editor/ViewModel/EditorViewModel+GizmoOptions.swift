//
//  EditorViewModel+GizmoOptions.swift
//  modlr3d
//
//  State behind the pills that ride under the move gizmo
//  (`GizmoOptionsOverlay`), the bottom readings bar's visibility rules
//  (`SelectionInfoBar`) and Measure's Bounds row.
//

import Foundation
import simd

extension EditorViewModel {
    /// A gizmo handle is being dragged or a typed value is being entered on
    /// it: the gizmo's own pills and the readings bar step aside.
    var gizmoEntryOrDragActive: Bool {
        if moveDragDelta != nil || scaleEntryActive
            || faceScaleSession != nil || faceRotateSession != nil
            || imageInteractionBaseline != nil { return true }
        if let orbit = rotationOrbit, !orbit.isEditing { return true }
        // A typed entry's field is drawn on the gizmo: with no gizmo there
        // is none, whatever was left open.
        return (axisEntryPart != nil || angleEntryPart != nil) && gizmoOrigin != nil
    }

    /// World point the Copy pill hangs under: the gizmo, or, for a sketch
    /// rotation (no gizmo), the centre of the shapes being turned.
    var gizmoOptionsAnchor: SIMD3<Double>? {
        if let origin = gizmoOrigin {
            return SIMD3(Double(origin.x), Double(origin.y), Double(origin.z))
        }
        guard let state = rotateAxisState, !state.sketchBaselines.isEmpty else { return nil }
        var sum = SIMD3<Double>.zero
        var count = 0
        for (sketch, ids) in state.sketchBaselines {
            for entity in sketch.entities where ids.contains(entity.id) {
                sum += sketch.plane.toWorld(Self.entityAnchor(entity))
                count += 1
            }
        }
        if count > 0 { return sum / Double(count) }
        return state.axisPoint
    }

    /// What the bottom readings bar shows. `selectionMeasurements` stays the
    /// full set (the agent snapshot reads it); the bar shows only what is
    /// worth a glance: nothing while a drag, typed entry or tool is up, none
    /// for one or 3+ bodies, only the distance between exactly two bodies,
    /// and a face's or sketch shapes' rows in full.
    var visibleSelectionReadings: [MeasurementRow] {
        // Decide hidden first: the rows can cost a kernel call.
        if gizmoEntryOrDragActive || isDraggingFace || editingExtrudeArrow
            || faceTransformActive || activeBodyTool != nil
            || pendingCreateTool != nil || selectedPlane != nil {
            return []
        }
        switch mode {
        case .selected, .editingPrimitive:
            guard selection.count == 2 else { return [] }
            return selectionMeasurements.filter { $0.rank == .pairDistance }
        case .faceSelected, .sketching:
            return selectionMeasurements
        case .idle:
            guard selection.isEmpty, selectedImage == nil, !selectedSketchEntityIDs.isEmpty else { return [] }
            return selectionMeasurements
        default:
            // Measure, picking modes, revolve / sweep / loft and the rest.
            return []
        }
    }

    /// Measure's "Bounds" row: the world box of the picked bodies, when the
    /// Object type has only bodies picked; nil otherwise.
    var measureBounds: String? {
        _ = session.changeCount
        _ = exactMetricsRevision
        guard measureType == .object, !measureItems.isEmpty else { return nil }
        var bodies: [Body] = []
        for item in measureItems {
            guard case let .body(id) = item.ref, let body = session.document.body(with: id) else { return nil }
            bodies.append(body)
        }
        let (maybeBox, needsExact) = MeasureKit.cachedOrMeshBoundingBox(bodies: bodies)
        for body in needsExact { scheduleExactMetricsWarming(for: body) }
        guard let box = maybeBox else { return nil }
        return Self.formattedBounds(box.max - box.min)
    }
}
