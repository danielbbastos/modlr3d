//
//  EditorViewModel+Drawings.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Drawings (spec §15).
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Add a sheet after the active one (same paper and bodies, nothing on
    /// it yet) and show it.
    func addDrawingSheet() {
        guard var pages = activeDrawing?.pages else { return }
        let at = min(activeSheet, pages.count - 1) + 1
        pages.insert(DrawingPage(following: pages[at - 1]), at: at)
        activeDrawing?.pages = pages
        selectDrawingSheet(at)
    }

    /// Remove the active sheet; the last one cannot go.
    func deleteDrawingSheet() {
        guard var pages = activeDrawing?.pages, pages.count > 1 else { return }
        pages.remove(at: min(activeSheet, pages.count - 1))
        activeDrawing?.pages = pages
        selectDrawingSheet(min(activeSheet, pages.count - 1))
    }

    func selectDrawingSheet(_ index: Int) {
        guard let count = activeDrawing?.sheetCount, (0..<count).contains(index) else { return }
        if index != activeSheet { resetDrawingTool() }
        activeSheet = index
    }

    /// A tap on the preview at `point` (sheet mm): Move selects the
    /// dimension or note under it; Dimension takes two points of one view
    /// (snapping to its corners and line ends) or two of its edges (their
    /// angle, or the gap between parallel ones) or an edge and a point;
    /// Note places a note — with a leader when tapped on a line of a view.
    func drawingTap(at point: SIMD2<Double>) {
        guard activeDrawing != nil else { return }
        let layout = drawingLayout()
        switch drawingTool {
        case .move:
            drawingSelectedAnnotation = DrawingAnnotationKit.annotation(at: point, in: layout)
        case .dimension:
            // A tap on a circle's outline, away from any corner, dimensions
            // the circle: its diameter, or an arc's radius.
            if drawingPendingPoint == nil, drawingPendingEdge == nil,
               !DrawingAnnotationKit.isNearStrongSnap(point, in: layout),
               let hit = DrawingCircleKit.circle(at: point, in: layout),
               let transform = layout.viewTransforms[hit.view] {
                let frame = layout.placedViews[hit.view] ?? (transform.at, transform.at)
                let leader = DrawingAnnotationKit.defaultCircleLeader(hit.circle, transform: transform, frame: frame)
                var dimension = DrawingAnnotation(kind: hit.circle.full ? .diameter : .radius, view: hit.view,
                                                  a: hit.circle.center, b: leader.rim)
                dimension.offset = leader.offset
                shownDrawing?.annotations.append(dimension)
                drawingSelectedAnnotation = dimension.id
                return
            }
            // A corner or line end first (unless the tap is right on a short
            // edge); then a straight edge; then the bare point.
            let pick = DrawingAnnotationKit.pick(point, in: layout)
            let edge = DrawingAnnotationKit.edge(at: point, in: layout, over: pick)
            var placed: DrawingAnnotation?
            if let edge {
                if let first = drawingPendingEdge {
                    placed = DrawingAnnotationKit.dimension(first, edge)
                } else if let first = drawingPendingPoint, first.view == edge.view {
                    placed = DrawingAnnotationKit.dimension(edge, point: first.point)
                }
                if placed == nil {
                    drawingPendingPoint = nil
                    drawingPendingEdge = edge
                    return
                }
            } else if let pick {
                if let first = drawingPendingEdge, first.view == pick.view {
                    placed = DrawingAnnotationKit.dimension(first, point: pick.point)
                } else if let first = drawingPendingPoint, first.view == pick.view,
                          simd_distance(first.point, pick.point) > 1e-6 {
                    var dimension = DrawingAnnotation(kind: .linear, view: pick.view, a: first.point, b: pick.point)
                    dimension.orientation = DrawingAnnotationKit.orientation(first.point, pick.point)
                    placed = dimension
                }
                if placed == nil {
                    drawingPendingEdge = nil
                    drawingPendingPoint = (pick.view, pick.point)
                    return
                }
            }
            drawingPendingPoint = nil
            drawingPendingEdge = nil
            guard var dimension = placed else { return }
            if let transform = layout.viewTransforms[dimension.view], let frame = layout.placedViews[dimension.view] {
                dimension.offset = dimension.kind == .angle
                    ? DrawingAnnotationKit.defaultAngleRadius(dimension, transform: transform)
                    : DrawingAnnotationKit.defaultOffset(dimension, transform: transform, frame: frame)
            }
            shownDrawing?.annotations.append(dimension)
            drawingSelectedAnnotation = dimension.id
        case .note:
            var note: DrawingAnnotation
            if let pick = DrawingAnnotationKit.pick(point, in: layout, pictorial: true),
               let transform = layout.viewTransforms[pick.view] {
                note = DrawingAnnotation(kind: .note, view: pick.view, a: pick.point, b: pick.point)
                if pick.snapped {
                    // On a line: the text up and to the right, pointing back.
                    note.leader = true
                    note.a = transform.view(transform.sheet(pick.point) + SIMD2(10, 8))
                }
            } else {
                // The bare sheet — not the grey around it.
                guard point.x >= 0, point.y >= 0, point.x <= layout.size.x, point.y <= layout.size.y else { return }
                note = DrawingAnnotation(kind: .note, view: "", a: point, b: point)
            }
            note.text = L("Note")
            shownDrawing?.annotations.append(note)
            drawingSelectedAnnotation = note.id
            drawingTool = .move
        case .centerline:
            drawingCenterlineTap(at: point, in: layout)
        case .boltCircle:
            drawingBoltCircleTap(at: point, in: layout)
        }
    }

    /// Bolt circle: three holes (a circle's outline stands for its centre)
    /// or points of one view. A tap on another view, or a third point in
    /// line with the first two, starts again from it.
    func drawingBoltCircleTap(at point: SIMD2<Double>, in layout: DrawingLayout) {
        let target: (view: String, point: SIMD2<Double>)
        if !DrawingAnnotationKit.isNearStrongSnap(point, in: layout),
           let hit = DrawingCircleKit.circle(at: point, in: layout) {
            target = (hit.view, hit.circle.center)
        } else if let pick = DrawingAnnotationKit.pick(point, in: layout) {
            target = (pick.view, pick.point)
        } else {
            return
        }
        guard let first = drawingPendingPoint, first.view == target.view else {
            drawingPendingPoint = target
            drawingPendingSecondPoint = nil
            return
        }
        guard let second = drawingPendingSecondPoint else {
            if simd_distance(first.point, target.point) > 1e-6 { drawingPendingSecondPoint = target }
            return
        }
        drawingPendingSecondPoint = nil
        guard let placed = DrawingAnnotationKit.boltCircle(view: target.view, first.point, second.point,
                                                           target.point) else {
            drawingPendingPoint = target
            return
        }
        drawingPendingPoint = nil
        shownDrawing?.annotations.append(placed)
        drawingSelectedAnnotation = placed.id
    }

    /// Centreline: a circle's outline stands for its centre; two parallel
    /// edges (hidden ones too) give the axis between them, two points the
    /// line through them.
    func drawingCenterlineTap(at point: SIMD2<Double>, in layout: DrawingLayout) {
        var placed: DrawingAnnotation?
        var target: (view: String, point: SIMD2<Double>)?
        var edge: DrawingEdgePick?
        if !DrawingAnnotationKit.isNearStrongSnap(point, in: layout),
           let hit = DrawingCircleKit.circle(at: point, in: layout) {
            target = (hit.view, hit.circle.center)
        } else {
            let pick = DrawingAnnotationKit.pick(point, in: layout)
            edge = DrawingAnnotationKit.edge(at: point, in: layout, over: pick, hidden: true)
            if let pick { target = (pick.view, pick.point) }
        }
        if let edge {
            if let first = drawingPendingEdge { placed = DrawingAnnotationKit.centerline(first, edge) }
            if placed == nil {
                drawingPendingPoint = nil
                drawingPendingEdge = edge
                return
            }
        } else if let target {
            if let first = drawingPendingPoint, first.view == target.view {
                placed = DrawingAnnotationKit.centerline(view: target.view, first.point, target.point)
            }
            if placed == nil {
                drawingPendingEdge = nil
                drawingPendingPoint = target
                return
            }
        }
        drawingPendingPoint = nil
        drawingPendingEdge = nil
        guard let placed else { return }
        shownDrawing?.annotations.append(placed)
        drawingSelectedAnnotation = placed.id
    }

    /// A drag starting at `point` grabs the dimension or note there (Move
    /// tool). False when there is none — the drag moves a view instead.
    func drawingAnnotationDragBegan(at point: SIMD2<Double>) -> Bool {
        guard drawingTool == .move,
              let id = DrawingAnnotationKit.annotation(at: point, in: drawingLayout()),
              let handle = drawingLayout().annotationHandles[id],
              // A centreline stays on its features: the drag moves the view.
              drawingAnnotations.first(where: { $0.id == id })?.isCenterline != true else { return false }
        drawingAnnotationGrab = (id, handle - point)
        drawingSelectedAnnotation = id
        return true
    }

    /// Drag the grabbed annotation: a dimension's line follows the finger
    /// out from the part; a note's text follows it.
    func drawingAnnotationDragged(to point: SIMD2<Double>) {
        guard let grab = drawingAnnotationGrab,
              let index = drawingAnnotations.firstIndex(where: { $0.id == grab.id }) else { return }
        let layout = drawingLayout()
        let annotation = drawingAnnotations[index]
        guard let transform = layout.viewTransforms[annotation.view] else { return }
        switch annotation.kind {
        case .linear:
            shownDrawing?.annotations[index].offset = DrawingAnnotationKit.offset(
                through: point, a: transform.sheet(annotation.a), b: transform.sheet(annotation.b),
                orientation: annotation.orientation)
        case .note:
            let handleToText = SIMD2(0, 3.5 / 2)
            shownDrawing?.annotations[index].a = transform.view(point + grab.offset - handleToText)
        case .diameter, .radius:
            let leader = DrawingAnnotationKit.circleLeader(
                through: point, center: annotation.a, radius: simd_distance(annotation.a, annotation.b),
                transform: transform)
            shownDrawing?.annotations[index].b = leader.rim
            shownDrawing?.annotations[index].offset = leader.offset
        case .angle:
            shownDrawing?.annotations[index].offset = DrawingAnnotationKit.angleRadius(
                through: point, annotation, transform: transform)
        case .centerline, .boltCircle:
            break
        }
    }

    func drawingAnnotationDragEnded() { drawingAnnotationGrab = nil }

    func deleteDrawingAnnotation(_ id: UUID) {
        shownDrawing?.annotations.removeAll { $0.id == id }
        if drawingSelectedAnnotation == id { drawingSelectedAnnotation = nil }
    }

    /// The view an annotation sits on, by name ("Front", "Section A-A", …).
    func drawingViewName(_ key: String) -> String {
        if key.isEmpty { return L("Sheet") }
        if let direction = DrawingViewDirection(rawValue: key) { return direction.title }
        if let section = drawingSections.first(where: { DrawingSheet.viewKey(section: $0.id) == key }) {
            return L("Section \(section.label)-\(section.label)")
        }
        if let detail = drawingDetails.first(where: { DrawingSheet.viewKey(detail: $0.id) == key }) {
            return L("Detail \(detail.label)")
        }
        return L("Removed View")
    }

    /// Add a section view cutting the front view through its middle.
    func addDrawingSection() {
        guard let drawing = activeDrawing else { return }
        shownDrawing?.sections.append(DrawingSectionView(label: drawing.nextLabel()))
    }

    /// Add a detail view of the front view's centre, at 2:1 the sheet scale.
    func addDrawingDetail() {
        guard let drawing = activeDrawing else { return }
        shownDrawing?.details.append(DrawingDetailView(label: drawing.nextLabel()))
    }

    /// Export ▸ Drawing…: the last drawing opened, or a new one when the
    /// design has none.
    func openDrawing(designName: String) {
        let drawings = session.document.drawings
        if let id = lastDrawingID, let drawing = drawings.first(where: { $0.id == id }) {
            activeDrawing = drawing
        } else if let drawing = drawings.last {
            activeDrawing = drawing
        } else {
            newDrawing(designName: designName)
            return
        }
        activeSheet = 0
        lastDrawingID = activeDrawing?.id
        showDrawingSheet = true
    }

    /// File ▸ New Drawing: a new drawing of the selected bodies (every
    /// visible body when none is selected), saved in the design.
    func newDrawing(designName: String) {
        commitActiveDrawing()
        // The design's other drawings set the style; its first starts from
        // the saved default title block, if there is one.
        var options = activeDrawing?.options ?? session.document.drawings.last?.options
            ?? AppSettings.shared.drawingTitleTemplate.map { $0.applied(to: DrawingOptions()) } ?? DrawingOptions()
        options.title = session.document.uniqueDrawingTitle(base: designName)
        let bodies = session.document.bodies.map(\.id).filter { selection.contains($0) }
        let drawing = SavedDrawing(options: options, bodyIDs: bodies)
        session.perform(AddDrawingCommand(drawing: drawing))
        activeDrawing = drawing
        activeSheet = 0
        lastDrawingID = drawing.id
        showDrawingSheet = true
    }

    /// Switch the sheet to another saved drawing.
    func selectDrawing(_ id: UUID) {
        guard id != activeDrawing?.id,
              let drawing = session.document.drawings.first(where: { $0.id == id }) else { return }
        commitActiveDrawing()
        activeDrawing = drawing
        activeSheet = 0
        lastDrawingID = id
        resetDrawingTool()
    }

    /// Delete the drawing on the sheet; the sheet moves to another drawing,
    /// or closes when it was the last.
    func deleteActiveDrawing() {
        guard let active = activeDrawing,
              let index = session.document.drawings.firstIndex(where: { $0.id == active.id }) else { return }
        session.perform(DeleteDrawingCommand(drawing: session.document.drawings[index], index: index))
        let rest = session.document.drawings
        activeDrawing = rest.isEmpty ? nil : rest[min(index, rest.count - 1)]
        activeSheet = 0
        lastDrawingID = activeDrawing?.id
        if activeDrawing == nil { showDrawingSheet = false }
    }

    /// Write the working copy back to the document (one undo step) if it
    /// changed.
    func commitActiveDrawing() {
        guard let active = activeDrawing,
              let saved = session.document.drawings.first(where: { $0.id == active.id }),
              saved != active else { return }
        session.perform(UpdateDrawingCommand(old: saved, new: active))
    }

    /// Done on the drawing sheet.
    func closeDrawing() {
        commitActiveDrawing()
        showDrawingSheet = false
        resetDrawingTool()
    }

    func resetDrawingTool() {
        drawingTool = .move
        drawingSelectedAnnotation = nil
    }

    /// The bodies `drawing` draws: its chosen ones (hidden or not), or every
    /// visible body.
    func drawingBodies(_ drawing: SavedDrawing) -> [Body] {
        let bodies = session.document.bodies
        guard !drawing.bodyIDs.isEmpty else { return bodies.filter { !$0.isHidden } }
        let chosen = Set(drawing.bodyIDs)
        return bodies.filter { chosen.contains($0.id) }
    }

    /// The laid-out sheet for the active drawing, memoized on the drawing
    /// and the document revision; projections are cached across option
    /// changes and view drags (projection is the slow part).
    func drawingLayout() -> DrawingLayout {
        let drawing = activeDrawing ?? SavedDrawing()
        let sheet = min(activeSheet, drawing.sheetCount - 1)
        let key = DrawingCacheKey(drawing: drawing, sheet: sheet, revision: session.changeCount,
                                  unit: AppSettings.shared.unit.rawValue)
        if let cached = drawingCache, cached.key == key { return cached.layout }
        let projectionKey = DrawingProjectionKey(revision: session.changeCount,
                                                 bodyIDs: drawing.onSheet(sheet).bodyIDs)
        if projectionKey != drawingProjectionKey {
            drawingViews.removeAll()
            drawingProjectionKey = projectionKey
        }
        let layout = drawingLayout(drawing, sheet: sheet, cache: drawingViews)
        drawingCache = (key, layout)
        return layout
    }

    /// Sheet `sheet` of `drawing`, laid out.
    func drawingLayout(_ drawing: SavedDrawing, sheet: Int, cache: DrawingViewCache) -> DrawingLayout {
        let unit = AppSettings.shared.unit
        return DrawingSheet.layout(
            bodies: drawingBodies(drawing.onSheet(sheet)).map(DrawingBodyInput.init(body:)),
            drawing: drawing, sheet: sheet,
            formatLength: { unit.compactLengthString(fromMM: $0) },
            formatFixed: { unit.fixedLengthString(fromMM: $0, decimals: $1) },
            date: DrawingSheet.isoDate(Date()), cache: cache)
    }

    /// The drawing as a file — every sheet in a PDF, the sheet on screen
    /// in SVG and DXF; nil (with an error) when nothing is drawn.
    func exportDrawing(_ format: DrawingFileFormat) -> Data? {
        let layout = drawingLayout()
        guard !layout.isEmpty else {
            errorMessage = L("Nothing to draw — the design has no visible bodies.")
            return nil
        }
        switch format {
        case .pdf:
            guard let drawing = activeDrawing, drawing.sheetCount > 1 else { return DrawingExport.pdf(layout) }
            return DrawingExport.pdf((0..<drawing.sheetCount).map { sheet in
                sheet == min(activeSheet, drawing.sheetCount - 1)
                    ? layout : drawingLayout(drawing, sheet: sheet, cache: DrawingViewCache())
            })
        case .svg: return Data(DrawingExport.svg(layout).utf8)
        case .dxf: return Data(DrawingExport.dxf(layout).utf8)
        }
    }

    /// 3MF of the whole document, or nil when empty.
    func exportThreeMF() -> Data? {
        exportableBodies().map { ThreeMFExporter.threeMF(bodies: $0) }
    }

    /// GLB of the whole document, or nil when empty.
    func exportGLB() -> Data? {
        exportableBodies().map { GLBExporter.glb(bodies: $0) }
    }

    /// USDZ of the whole document (plan §B14); nil when the design is empty
    /// or ModelIO on this platform cannot write USDZ (the UI hides the
    /// entries via `USDZExporter.isSupported`, so this error is a fallback).
    func exportUSDZ() -> Data? {
        guard let bodies = exportableBodies() else { return nil }
        guard let data = USDZExporter.usdz(bodies: bodies) else {
            reportFailure(L("Couldn't export USDZ on this device."))
            return nil
        }
        return data
    }

    /// Per-body OBJ payloads for the "Separate File per Body" export option
    /// (plan §B14); nil (with a user-facing error) when the design is empty.
    func exportOBJPerBody() -> [(name: String, data: Data)]? {
        exportableBodies().map { bodies in
            bodies.map { ($0.name, Data(OBJExporter.obj(bodies: [$0]).utf8)) }
        }
    }

    /// Per-body GLB payloads, mirroring `exportOBJPerBody`.
    func exportGLBPerBody() -> [(name: String, data: Data)]? {
        exportableBodies().map { bodies in
            bodies.map { ($0.name, GLBExporter.glb(bodies: [$0])) }
        }
    }

    /// STEP AP214 of every ANALYTIC body (spec §12.2), or nil with a
    /// user-facing error. Unlike the mesh formats above this one carries the
    /// exact B-rep, so a cylinder arrives in the other CAD tool as a cylinder
    /// — which is also why mesh-only bodies can't ride along: they are named
    /// in a notice instead of being quietly triangulated.
    func exportSTEP(format: ExchangeFormat = .step) -> Data? {
        guard let bodies = exportableBodies() else { return nil }
        let name = format.title
        switch STEPKit.export(bodies: bodies, format: format) {
        case let .success(data, skipped):
            if !skipped.isEmpty {
                showNotice(skippedNotice(skipped, format: name))
            }
            return data
        case let .nothingAnalytic(skipped):
            errorMessage = skipped.count == 1
                ? "“\(skipped[0])” has no analytic B-rep, so there is nothing to write "
                  + "to \(name). Bodies imported as meshes can be exported as STL, OBJ, GLB or 3MF."
                : "None of these \(skipped.count) bodies has an analytic B-rep, so there is "
                  + "nothing to write to \(name). Mesh bodies can be exported as STL, OBJ, GLB or 3MF."
            return nil
        case .failed:
            reportFailure(L("Couldn't write the \(name) file — please try again."))
            return nil
        }
    }

    /// FreeCAD document (.FCStd): the analytic bodies as Part features, with
    /// their colours; mesh-only bodies skipped by name, as for STEP.
    func exportFreeCAD(documentName: String) -> Data? {
        guard let bodies = exportableBodies() else { return nil }
        switch FreeCADKit.export(bodies: bodies, documentLabel: documentName) {
        case let .success(data, skipped):
            if !skipped.isEmpty { showNotice(skippedNotice(skipped, format: "FreeCAD")) }
            return data
        case let .nothingAnalytic(skipped):
            errorMessage = skipped.count == 1
                ? L("“\(skipped[0])” has no analytic B-rep, so there is nothing to write "
                  + "to a FreeCAD file. Bodies imported as meshes can be exported as STL, OBJ, GLB or 3MF.")
                : L("None of these \(skipped.count) bodies has an analytic B-rep, so there is "
                  + "nothing to write to a FreeCAD file. Mesh bodies can be exported as STL, OBJ, GLB or 3MF.")
            return nil
        case .failed:
            reportFailure(L("Couldn't write the FreeCAD file — please try again."))
            return nil
        }
    }

    /// "2 mesh-only bodies were skipped (Imported, Imported 2)" — the names
    /// matter, because a partial export otherwise looks like a complete one.
    func skippedNotice(_ skipped: [String], format: String = "STEP") -> String {
        let names = skipped.prefix(3).joined(separator: ", ")
        let more = skipped.count > 3 ? L(", +\(skipped.count - 3) more") : ""
        return LCount(skipped.count,
                      one: "\(format) skipped \(skipped.count) mesh-only body (\(names)\(more)).",
                      other: "\(format) skipped \(skipped.count) mesh-only bodies (\(names)\(more)).")
    }

    /// DXF of the active sketch while sketching, else of the ground-plane
    /// sketch (plan §B14, spec §12); nil (with a user-facing error) when
    /// neither has entities.
    func exportDXF() -> Data? {
        let sketch = activeSketch
            ?? session.document.sketches.first { $0.plane.isCoincident(with: .ground) }
        guard let sketch, !sketch.entities.isEmpty else {
            errorMessage = L("Nothing to export — draw a sketch on the ground plane first.")
            return nil
        }
        return Data(DXFKit.exportSketch(entities: sketch.entities, plane: sketch.plane).utf8)
    }

    /// File ▸ Export ▸ SVG from Sketch: the same sketch DXF exports, as an SVG
    /// drawing in millimetres.
    func exportSVG() -> Data? {
        let sketch = activeSketch
            ?? session.document.sketches.first { $0.plane.isCoincident(with: .ground) }
        guard let sketch, !sketch.entities.isEmpty else {
            errorMessage = L("Nothing to export — open a sketch, or draw one on the ground plane first.")
            return nil
        }
        return Data(SVGKit.exportSketch(entities: sketch.entities).utf8)
    }

    /// DXF import (plan §B14, spec §12.1): parsed entities land in the
    /// ground-plane sketch — reused when one exists (unhiding it if an
    /// extrude auto-hid it), created otherwise — as ONE CompositeCommand so
    /// a single undo removes everything the import added.
    func importDXF(data: Data, fileName: String) {
        let entities = DXFKit.importDXF(data)
        guard !entities.isEmpty else {
            errorMessage = L("Couldn't import “\(fileName)” — no supported DXF entities found.")
            return
        }
        cancelTransientPicks()
        if case .sketching = mode { finishSketch() }
        var commands: [DocumentCommand] = []
        let sketch: Sketch
        if let existing = session.document.sketches.first(where: {
            $0.plane.isCoincident(with: .ground)
        }) {
            sketch = existing
            if existing.isHidden {
                commands.append(SetItemVisibilityCommand(
                    item: .sketch(existing.id), isHidden: false
                ))
            }
        } else {
            sketch = Sketch(name: session.document.uniqueSketchName(), plane: .ground)
            commands.append(AddSketchCommand(sketch: sketch))
        }
        commands.append(AddSketchEntitiesCommand(
            sketchID: sketch.id, entities: entities, title: L("Import DXF")
        ))
        session.perform(CompositeCommand(title: L("Import DXF"), commands: commands))
        mode = .idle
        cameraControl?.moveCameraHeadOn(to: sketch.plane)
    }

    /// Screenshot PNG at the requested size, or nil (with a user-facing
    /// error) when the viewport is not ready.
    func captureScreenshot(
        width: Int, height: Int, transparentBackground: Bool, showGrid: Bool
    ) -> Data? {
        guard let data = screenshotProvider?(width, height, transparentBackground, showGrid) else {
            errorMessage = L("Couldn't capture a screenshot — please try again.")
            return nil
        }
        return data
    }

    /// STL import (spec §12.1): parsed mesh becomes a body named after the
    /// file, with its pivot at the mesh AABB center.
    func importSTL(data: Data, fileName: String) {
        let mesh: RenderMesh
        do {
            mesh = try STLImporter.importSTL(data)
        } catch {
            errorMessage = L("Couldn't import “\(fileName)” — not a valid STL file.")
            return
        }
        // Recenter local coordinates so the gizmo pivot sits at the AABB
        // center instead of wherever the file's origin happened to be.
        var recentered = mesh
        let aabb = mesh.localAABB
        let center = (aabb.min + aabb.max) * 0.5
        for i in recentered.positions.indices {
            recentered.positions[i] -= center
        }
        var transform = Transform3D.identity
        transform.translation = SIMD3<Double>(center)

        let stem = (fileName as NSString).deletingPathExtension
        let base = stem.isEmpty ? L("Imported") : stem
        var document = session.document
        let body = Body(
            id: BodyID(),
            name: document.uniqueBodyName(base: base),
            transform: transform,
            primitive: nil,
            render: recentered,
            revision: document.nextRevision()
        )
        cancelTransientPicks()
        session.perform(AddBodyCommand(body: body, title: L("Import \(body.name)")))
        selection = [body.id]
        mode = .idle
        cameraControl?.fitScene()
    }

    /// STEP import (spec §12.1): every solid in the file becomes its own body,
    /// carrying its analytic `brep` — so an imported part can be filleted,
    /// shelled and booleaned on the OCCT path exactly like one modelled here.
    /// All of them land as ONE undo step.
    func importSTEP(data: Data, fileName: String, format: ExchangeFormat = .step) {
        let read = STEPKit.read(from: data, format: format)
        lastSTEPReadSummary = read.summary
        let solids = read.solids
        guard !solids.isEmpty else {
            errorMessage = read.summary.dropped > 0
                ? LCount(read.summary.dropped, one: "Couldn't import “\(fileName)” — its \(read.summary.dropped) shape could not be healed into valid geometry.", other: "Couldn't import “\(fileName)” — its \(read.summary.dropped) shapes could not be healed into valid geometry.")
                : L("Couldn't import “\(fileName)” — no solids found in the \(format.title) file.")
            return
        }
        let stem = (fileName as NSString).deletingPathExtension
        let base = stem.isEmpty ? L("Imported") : stem
        // A local COPY of the document, grown as we go: `uniqueBodyName` reads
        // the bodies it can see, and a multi-solid file has to number its own
        // parts before any of them reach the real document.
        var document = session.document
        var bodies: [Body] = []
        for (index, handle) in solids.enumerated() {
            // The file's own name and colours for this solid, when it has
            // them (#133); otherwise the file name, as before.
            let part = index < read.parts.count ? read.parts[index] : STEPPart()
            let name = document.uniqueBodyName(base: part.usableName ?? base)
            guard var body = STEPKit.body(
                from: handle, name: name, revision: document.nextRevision()) else { continue }
            STEPKit.apply(part, to: &body)
            document.bodies.append(body)
            bodies.append(body)
        }
        guard !bodies.isEmpty else {
            reportFailure(L("Couldn't import “\(fileName)” — its solids could not be meshed."))
            return
        }
        cancelTransientPicks()
        session.perform(CompositeCommand(
            title: L("Import \(format.title)"),
            commands: bodies.map { AddBodyCommand(body: $0, title: L("Import \($0.name)")) }))
        selection = Set(bodies.map(\.id))
        mode = .idle
        fitImported(bodies)
        var notes: [String] = []
        if bodies.count < solids.count {
            notes.append(L("Imported \(bodies.count) of \(solids.count) shapes — "
                         + "the rest could not be meshed."))
        }
        // Stitched shells, open sheets, dropped shapes: say so, or a file
        // that lost its package body reads as a clean success.
        let summary = read.summary.notice
        if !summary.isEmpty { notes.append(summary) }
        if !notes.isEmpty { showNotice(notes.joined(separator: " ")) }
    }

    /// Frame what an import added, from the bodies themselves: the scene
    /// the renderer last drew does not hold them yet (on the web it is
    /// rebuilt after this call returns), so `fitScene` would frame the
    /// design as it was.
    func fitImported(_ bodies: [Body]) {
        guard let bounds = SlicerExport.worldBounds(bodies) else {
            cameraControl?.fitScene()
            return
        }
        cameraControl?.fitTo(bounds: (SIMD3<Float>(bounds.min), SIMD3<Float>(bounds.max)))
    }

    /// FreeCAD import (.FCStd): each visible object with a shape becomes a
    /// body — exact, like STEP — named by its label, in its colour, placed by
    /// its App::Part containers. One undo step.
    func importFreeCAD(data: Data, fileName: String) {
        let contents: FreeCADKit.Contents
        do {
            contents = try FreeCADKit.parts(from: data)
        } catch FreeCADKit.ReadError.tooLarge {
            errorMessage = L("Couldn't import “\(fileName)” — it has more than \(FreeCADKit.maxObjects) objects.")
            return
        } catch {
            errorMessage = L("Couldn't import “\(fileName)” — it isn't a FreeCAD document.")
            return
        }
        var document = session.document
        var bodies: [Body] = []
        var unreadable = 0
        for part in contents.parts {
            guard let handle = OCCTKernel.deserialize(part.brep) else {
                unreadable += 1
                continue
            }
            let name = document.uniqueBodyName(base: part.label)
            guard var body = STEPKit.body(from: handle, name: name, revision: document.nextRevision()) else {
                unreadable += 1
                continue
            }
            body.transform = part.placement
            if let color = part.color { body.material = BodyMaterialSpec(baseColor: color) }
            document.bodies.append(body)
            bodies.append(body)
        }
        guard !bodies.isEmpty else {
            errorMessage = L("Couldn't import “\(fileName)” — no visible solids or surfaces found in the FreeCAD document.")
            return
        }
        cancelTransientPicks()
        session.perform(CompositeCommand(
            title: L("Import FreeCAD"),
            commands: bodies.map { AddBodyCommand(body: $0, title: L("Import \($0.name)")) }))
        selection = Set(bodies.map(\.id))
        mode = .idle
        fitImported(bodies)
        let left = unreadable + contents.skipped
        if left > 0 {
            showNotice(L("Imported \(bodies.count) of \(bodies.count + left) objects — "
                       + "the rest had no shape this app can read."))
        }
    }

    /// Mesh import for glTF/GLB, USDZ and OBJ (+MTL/textures, alone or in a
    /// zip). Every part becomes its own body — texture coordinates and the
    /// albedo image ride along on the mesh and material — and all of them
    /// land as ONE undo step, like STEP.
    /// Parse a mesh file without applying units, for the import prompt.
    /// Sets `errorMessage` and returns nil when the file can't be read.
    func probeMesh(data: Data, fileName: String, siblings: [String: Data] = [:]) -> MeshImportProbe? {
        do {
            return try MeshImportKit.probe(data: data, fileName: fileName, siblings: siblings)
        } catch MeshImportError.unsupportedFormat(let what) {
            errorMessage = L("Couldn't import “\(fileName)” — \(what.isEmpty ? "unknown" : what) files aren't supported.")
        } catch MeshImportError.empty {
            errorMessage = L("Couldn't import “\(fileName)” — no triangle meshes found.")
        } catch MeshImportError.malformed(let what) {
            errorMessage = L("Couldn't import “\(fileName)” — \(what).")
        } catch {
            reportFailure(L("Couldn't import “\(fileName)” — \(error)."))
        }
        return nil
    }

    /// Import with the detected unit, or `unitScale` mm per file unit (the
    /// bridge's `units`). The UI goes through `probeMesh` + the prompt +
    /// `importParts` instead so the user chooses.
    func importMesh(data: Data, fileName: String, siblings: [String: Data] = [:],
                    unitScale: Double? = nil) {
        guard let probe = probeMesh(data: data, fileName: fileName, siblings: siblings) else { return }
        importParts(MeshImportKit.scaled(probe.parts, by: unitScale ?? probe.detectedScale),
                    fileName: fileName)
    }

    /// Parts (already in millimetres) become mesh bodies, one undo step.
    func importParts(_ parts: [ImportedPart], fileName: String) {
        let stem = (fileName as NSString).deletingPathExtension
        let fallback = stem.isEmpty ? L("Imported") : stem
        var document = session.document
        var bodies: [Body] = []
        for part in parts where part.mesh.indices.count >= 3 {
            // Pivot at the part's AABB centre, like STL; the file's placement
            // survives in the transform.
            var mesh = part.mesh
            let aabb = mesh.localAABB
            let center = (aabb.min + aabb.max) * 0.5
            for i in mesh.positions.indices { mesh.positions[i] -= center }
            var transform = Transform3D.identity
            transform.translation = SIMD3<Double>(center)
            // A part the file never named ("Part", "Part (material)") takes
            // the file's own name instead.
            var base = part.name.trimmingCharacters(in: .whitespaces)
            if base.isEmpty || base == "Part" { base = fallback }
            else if base.hasPrefix("Part (") { base = fallback + base.dropFirst(4) }
            var body = Body(
                id: BodyID(),
                name: document.uniqueBodyName(base: base),
                transform: transform,
                primitive: nil,
                render: mesh,
                revision: document.nextRevision())
            body.material = part.material?.clamped
            document.bodies.append(body)
            bodies.append(body)
        }
        guard !bodies.isEmpty else {
            errorMessage = L("Couldn't import “\(fileName)” — no triangle meshes found.")
            return
        }
        cancelTransientPicks()
        session.perform(CompositeCommand(
            title: L("Import \(fallback)"),
            commands: bodies.map { AddBodyCommand(body: $0, title: L("Import \($0.name)")) }))
        selection = Set(bodies.map(\.id))
        mode = .idle
        cameraControl?.fitScene()
        let textured = bodies.filter { $0.material?.baseColorTexture != nil }.count
        // An open mesh — a scan, a single sheet, a file that lost half its
        // triangles — imports fine, but it is not a solid: it encloses no
        // volume and booleans and STEP have nothing to work on. Say so
        // rather than let a zero-volume body pass as a clean success (the
        // CAD test pack's open-triangle case, 2026-10-21).
        let open = bodies.compactMap { body -> String? in
            let edges = MeshIntegrity.openEdgeCount(body.render)
            return edges > 0 ? LCount(edges, one: "\(body.name) (\(edges) open edge)", other: "\(body.name) (\(edges) open edges)") : nil
        }
        var notice = ""
        if bodies.count > 1 || textured > 0 {
            notice = textured > 0
                ? LCount(bodies.count, one: "Imported \(bodies.count) part, \(textured) textured.",
                         other: "Imported \(bodies.count) parts, \(textured) textured.")
                : LCount(bodies.count, one: "Imported \(bodies.count) part.", other: "Imported \(bodies.count) parts.")
        }
        if !open.isEmpty {
            notice += (notice.isEmpty ? "" : " ")
                + L("Open mesh, not a solid: \(open.joined(separator: ", ")) — "
                + "no enclosed volume; booleans and STEP export need a closed mesh.")
        }
        if !notice.isEmpty { showNotice(notice) }
    }

    func saveThumbnail() {
        if let data = thumbnailProvider?() {
            session.project.thumbnail = data
        }
    }

    /// Translucent bordered quad for a plane (construction planes and the
    /// pending Construct ▸ Plane preview), drawn via the fill/line batches.
    func appendPlaneQuad(
        _ plane: SketchPlane, size: Double,
        fill: SIMD4<Float>, border: SIMD4<Float>,
        into scene: inout ViewportScene
    ) {
        let h = size / 2
        let corners = [
            SIMD2(-h, -h), SIMD2(h, -h), SIMD2(h, h), SIMD2(-h, h),
        ].map { (corner: SIMD2<Double>) -> SIMD3<Float> in
            let world = plane.toWorld(corner)
            return SIMD3(Float(world.x), Float(world.y), Float(world.z))
        }
        scene.profileFills.append(SketchFillBatch(
            triangles: [corners[0], corners[1], corners[2], corners[0], corners[2], corners[3]],
            color: fill
        ))
        scene.sketchLines.append(SketchLineBatch(
            segments: [corners[0], corners[1], corners[1], corners[2],
                       corners[2], corners[3], corners[3], corners[0]],
            color: border
        ))
    }
}
