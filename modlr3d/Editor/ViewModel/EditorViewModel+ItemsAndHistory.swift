//
//  EditorViewModel+ItemsAndHistory.swift
//  modlr3d
//
//  Extracted from EditorViewModel.swift: Insert/edit image, items manager, axis actions, feature graph recording, history, variables, search, visibility.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

extension EditorViewModel {
    /// Arm the plane pick for freshly picked image bytes (Photos or Files).
    func beginInsertImage(data: Data) {
        cancelTransientPicks()
        cancelTool()
        if case .sketching = mode { finishSketch() }
        selection.removeAll()
        selectedImageID = nil
        pendingImageData = data
        mode = .pickingImagePlane
    }

    func cancelImagePlanePick() {
        pendingImageData = nil
        if case .pickingImagePlane = mode {
            mode = .idle
        }
    }

    /// Tap routing while the image plane tiles are up: a tile hosts the
    /// image; anywhere else defaults to the ground plane.
    func handleImagePlanePick(ray: Ray) {
        guard let data = pendingImageData else {
            mode = .idle
            return
        }
        let tiles = worldPlaneTiles + constructionPlaneTiles
        let plane = PlanePicking.pick(ray: ray, tiles: tiles)?.tile.plane ?? .ground
        pendingImageData = nil
        insertImage(data: data, on: plane)
    }

    /// Width × height (mm) for a picture of the given pixel size, scaled so
    /// the larger side is `maxDimension` with aspect preserved.
    nonisolated static func insertedImageSize(
        pixelWidth: Double, pixelHeight: Double,
        maxDimension: Double = EditorViewModel.insertedImageMaxDimension
    ) -> (width: Double, height: Double) {
        guard pixelWidth > 0, pixelHeight > 0 else {
            return (maxDimension, maxDimension)
        }
        let scale = maxDimension / max(pixelWidth, pixelHeight)
        return (pixelWidth * scale, pixelHeight * scale)
    }

    /// Pixel size decoded from the encoded bytes (ImageIO), or nil when the
    /// bytes are not a decodable picture.
    nonisolated static func imagePixelSize(of data: Data) -> (width: Double, height: Double)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double
        else { return nil }
        return (width, height)
    }

    /// Place the picture on `plane` as an InsertedImage (~50 mm max
    /// dimension, aspect preserved) and select it.
    func insertImage(data: Data, on plane: SketchPlane) {
        guard let pixels = Self.imagePixelSize(of: data) else {
            mode = .idle
            errorMessage = L("Couldn't read the selected image.")
            return
        }
        let size = Self.insertedImageSize(pixelWidth: pixels.width, pixelHeight: pixels.height)
        let image = InsertedImage(
            name: session.document.uniqueImageName(),
            plane: plane,
            width: size.width,
            height: size.height,
            imageData: data
        )
        session.perform(AddImageCommand(image: image))
        session.save()
        selectedImageID = image.id
        mode = .idle
        cameraControl?.fitTo(bounds: Self.imageBounds(image))
    }

    /// World AABB of an image quad (zoom-to and post-insert framing).
    nonisolated static func imageBounds(
        _ image: InsertedImage
    ) -> (min: SIMD3<Float>, max: SIMD3<Float>) {
        let hw = image.width / 2
        let hh = image.height / 2
        let corners = [
            SIMD2(-hw, -hh), SIMD2(hw, -hh), SIMD2(hw, hh), SIMD2(-hw, hh),
        ].map { image.plane.toWorld($0) }
        var lo = SIMD3<Float>(Float(corners[0].x), Float(corners[0].y), Float(corners[0].z))
        var hi = lo
        for corner in corners {
            let p = SIMD3<Float>(Float(corner.x), Float(corner.y), Float(corner.z))
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }

    /// Nearest visible image quad under the ray (tap routing).
    func imageHit(ray: Ray) -> (id: InsertedImageID, distance: Float)? {
        var best: (id: InsertedImageID, distance: Float)?
        for image in session.document.images where !image.isHidden {
            let plane = image.plane
            let origin = SIMD3<Float>(
                Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z)
            )
            let n = plane.normal
            let normal = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
            guard let t = ray.intersect(planePoint: origin, planeNormal: normal) else {
                continue
            }
            let world = ray.point(at: t)
            let local = plane.toLocal(SIMD3(Double(world.x), Double(world.y), Double(world.z)))
            guard abs(local.x) <= image.width / 2, abs(local.y) <= image.height / 2 else {
                continue
            }
            if best == nil || t < best!.distance {
                best = (image.id, t)
            }
        }
        return best
    }

    func beginImageInteraction() {
        imageInteractionBaseline = selectedImage
        imageInteractionPerformed = false
    }

    func endImageInteraction() {
        guard imageInteractionBaseline != nil else { return }
        imageInteractionBaseline = nil
        imageInteractionPerformed = false
        session.save()
    }

    /// Route an edited snapshot through UpdateImageCommand: inside an
    /// interaction the first change performs and the rest amend-coalesce;
    /// outside (typed field edits) each change is its own undo step.
    func commitImageEdit(_ after: InsertedImage, title: String) {
        if let baseline = imageInteractionBaseline {
            guard after != baseline else { return }
            let command = UpdateImageCommand(before: baseline, after: after, title: title)
            if imageInteractionPerformed {
                session.amend(command)
            } else {
                session.perform(command)
                imageInteractionPerformed = true
            }
        } else if let current = selectedImage, after != current {
            session.perform(UpdateImageCommand(before: current, after: after, title: title))
            session.save()
        }
    }

    /// Gizmo drag: translate in-plane by the world delta's in-plane component.
    func updateImageMove(delta: SIMD3<Float>) {
        guard let baseline = imageInteractionBaseline else { return }
        let worldDelta = SIMD3<Double>(Double(delta.x), Double(delta.y), Double(delta.z))
        let plane = baseline.plane
        let du = simd_dot(worldDelta, plane.xAxis)
        let dv = simd_dot(worldDelta, plane.yAxis)
        var after = baseline
        after.plane.origin = plane.origin + plane.xAxis * du + plane.yAxis * dv
        commitImageEdit(after, title: L("Move Image"))
    }

    /// Copy badge on an image (spec §5.1 convention): the drag moves a clone.
    func duplicateSelectedImageForDrag() {
        guard let image = selectedImage else { return }
        let clone = InsertedImage(
            name: session.document.uniqueImageName(),
            plane: image.plane,
            width: image.width,
            height: image.height,
            opacity: image.opacity,
            imageData: image.imageData
        )
        session.perform(AddImageCommand(image: clone))
        selectedImageID = clone.id
    }

    /// Opacity slider (0…1); wrap scrubs in begin/endImageInteraction.
    func setImageOpacity(_ value: Double) {
        guard var after = imageInteractionBaseline ?? selectedImage else { return }
        after.opacity = min(max(value, 0), 1)
        commitImageEdit(after, title: L("Image Opacity"))
    }

    /// Size field: rescale so the larger side is `value` mm, keeping aspect.
    func setImageMaxDimension(_ value: Double) {
        guard let current = selectedImage, value > 0.01 else { return }
        let size = Self.insertedImageSize(
            pixelWidth: current.width, pixelHeight: current.height, maxDimension: value
        )
        var after = current
        after.width = size.width
        after.height = size.height
        commitImageEdit(after, title: L("Resize Image"))
    }

    /// Row tap in the Items panel: select the image (idle-mode gizmo + bar).
    func selectImageItem(_ id: InsertedImageID) {
        guard session.document.imageIndex(of: id) != nil else { return }
        if case .sketching = mode { finishSketch() }
        cancelTransientPicks()
        switchingSelection {
            cancelTool()
            selection.removeAll()
            selectedPlaneID = nil
            selectedImageID = id
        }
        mode = .idle
    }

    func setImageHidden(_ id: InsertedImageID, hidden: Bool) {
        session.perform(SetItemVisibilityCommand(imageID: id, isHidden: hidden))
    }

    func renameImage(_ id: InsertedImageID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = session.document.images.first(where: { $0.id == id })?.name,
              !trimmed.isEmpty, trimmed != current
        else { return }
        session.perform(RenameItemCommand(imageID: id, before: current, after: trimmed))
    }

    func deleteImage(_ id: InsertedImageID) {
        guard let command = RemoveImageCommand(id: id, document: session.document) else { return }
        endImageInteraction()
        session.perform(command)
        if selectedImageID == id {
            selectedImageID = nil
        }
        session.save()
    }

    func zoomToImage(_ id: InsertedImageID) {
        guard let image = session.document.images.first(where: { $0.id == id }) else { return }
        cameraControl?.fitTo(bounds: Self.imageBounds(image))
    }

    /// New folder. With no explicit members it takes the current body
    /// selection.
    @discardableResult
    func createItemFolder(named name: String? = nil, in parent: ItemFolderID? = nil,
                          containing keys: [DocumentItemKey]? = nil) -> ItemFolderID {
        let tree = itemFolderTree
        let members = keys ?? session.document.bodies
            .filter { selection.contains($0.id) }
            .map { DocumentItemKey.body($0.id) }
        let folder = ItemFolder(name: name ?? tree.uniqueName(), parentID: parent, members: members)
        session.perform(SetItemFoldersCommand(
            title: L("New Folder"), before: tree.folders, after: tree.adding(folder)))
        return folder.id
    }

    func renameItemFolder(_ id: ItemFolderID, to newName: String) {
        let tree = itemFolderTree
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let current = tree.folder(id)?.name, !trimmed.isEmpty, trimmed != current else { return }
        session.perform(SetItemFoldersCommand(
            title: L("Rename Folder"), before: tree.folders, after: tree.renaming(id, to: trimmed)))
    }

    /// Move items into a folder (`nil` = out of every folder).
    func moveItems(_ keys: [DocumentItemKey], toFolder destination: ItemFolderID?) {
        let tree = itemFolderTree
        let after = tree.moving(keys, to: destination)
        guard after != tree.folders else { return }
        let title = destination.flatMap { tree.folder($0)?.name }
            .map { L("Move to \($0)") } ?? L("Move out of Folder")
        session.perform(SetItemFoldersCommand(title: title, before: tree.folders, after: after))
    }

    func moveItemFolder(_ id: ItemFolderID, into parent: ItemFolderID?) {
        let tree = itemFolderTree
        guard tree.canMove(folder: id, into: parent), tree.parent(of: id) != parent else { return }
        session.perform(SetItemFoldersCommand(
            title: L("Move Folder"), before: tree.folders, after: tree.reparenting(id, to: parent)))
    }

    /// Remove the folder only; what it held moves up a level.
    func removeItemFolder(_ id: ItemFolderID) {
        let tree = itemFolderTree
        guard tree.folder(id) != nil else { return }
        session.perform(SetItemFoldersCommand(
            title: L("Remove Folder"), before: tree.folders, after: tree.removingKeepingContents(id)))
    }

    /// Delete the folder, its subfolders and every item inside — one undo
    /// step. Mode/tool cleanup mirrors `deleteItem` for each kind.
    func deleteItemFolderAndItems(_ id: ItemFolderID) {
        let tree = itemFolderTree
        guard tree.folder(id) != nil else { return }
        let keys = tree.keys(inSubtree: id)
        dropConstructionPicks(among: keys)
        var bodyIDs = Set<BodyID>()
        // Leave any state that points at a doomed item BEFORE snapshotting
        // the document for the delete commands (finishing a sketch can edit it).
        for key in keys {
            switch key {
            case .body(let bodyID):
                bodyIDs.insert(bodyID)
            case .sketch(let sketchID):
                if toolContext?.uses(sketchID) == true { cancelTool() }
                if case .sketching(let active, _) = mode, active == sketchID { finishSketch() }
            case .image(let imageID):
                endImageInteraction()
                if selectedImageID == imageID { selectedImageID = nil }
            case .plane, .axis:
                break
            }
        }
        if !bodyIDs.isEmpty {
            // An armed boolean only lets the doomed bodies go.
            cancelTransientPicks(keepingBooleanTool: true)
            pruneBooleanTool(removing: bodyIDs)
            if let source = toolContext?.sourceBody, bodyIDs.contains(source) { cancelTool() }
            selection.subtract(bodyIDs)
            switch mode {
            case .editingPrimitive(let selected) where bodyIDs.contains(selected),
                 .selected(let selected) where bodyIDs.contains(selected),
                 .faceSelected(let selected) where bodyIDs.contains(selected):
                mode = .idle
            case .pickingSplitCutter(let target) where bodyIDs.contains(target),
                 .pickingImprintSketch(let target) where bodyIDs.contains(target):
                mode = .idle
            default:
                break
            }
        }
        let document = session.document
        var commands: [DocumentCommand] = [SetItemFoldersCommand(
            title: L("Delete Folder"), before: tree.folders, after: tree.removingSubtree(id))]
        for key in keys {
            switch key {
            case .body:
                break
            case .sketch(let sketchID):
                if let command = DeleteSketchCommand(id: sketchID, document: document) {
                    commands.append(command)
                }
            case .plane(let planeID):
                if let command = DeletePlaneCommand(id: planeID, document: document) {
                    commands.append(command)
                }
            case .axis(let axisID):
                if let command = DeleteAxisCommand(id: axisID, document: document) {
                    commands.append(command)
                }
            case .image(let imageID):
                if let command = RemoveImageCommand(id: imageID, document: document) {
                    commands.append(command)
                }
            }
        }
        // The bodies go through `deleteBodies`, which records the delete in
        // the history so a later rebuild does not bring them back.
        let liveBodies = bodyIDs.filter { document.body(with: $0) != nil }
        session.deleteBodies(Set(liveBodies),
                             with: CompositeCommand(title: L("Delete Folder"), commands: commands),
                             title: L("Delete Folder")) { [weak self] in
            self?.session.save()
        }
    }

    /// Whether a scene item is hidden; nil when the item no longer exists.
    func isItemHidden(_ key: DocumentItemKey) -> Bool? {
        let document = session.document
        switch key {
        case .body(let id): return document.body(with: id)?.isHidden
        case .sketch(let id): return document.sketches.first { $0.id == id }?.isHidden
        case .plane(let id): return document.planes.first { $0.id == id }?.isHidden
        case .axis(let id): return document.axes.first { $0.id == id }?.isHidden
        case .image(let id): return document.images.first { $0.id == id }?.isHidden
        }
    }

    /// A folder reads hidden when every item in its subtree is hidden.
    func itemFolderIsHidden(_ id: ItemFolderID) -> Bool {
        let states = itemFolderTree.keys(inSubtree: id).compactMap(isItemHidden)
        return !states.isEmpty && states.allSatisfy { $0 }
    }

    /// The folder eye: hide everything inside, or show everything inside,
    /// as one undo step.
    func setItemFolderHidden(_ id: ItemFolderID, hidden: Bool) {
        if hidden { dropConstructionPicks(among: itemFolderTree.keys(inSubtree: id)) }
        var commands: [DocumentCommand] = []
        for key in itemFolderTree.keys(inSubtree: id) {
            guard let current = isItemHidden(key), current != hidden else { continue }
            switch key {
            case .body(let bodyID):
                commands.append(SetItemVisibilityCommand(item: .body(bodyID), isHidden: hidden))
            case .sketch(let sketchID):
                commands.append(SetItemVisibilityCommand(item: .sketch(sketchID), isHidden: hidden))
            case .plane(let planeID):
                commands.append(SetItemVisibilityCommand(item: .plane(planeID), isHidden: hidden))
            case .axis(let axisID):
                commands.append(SetAxisHiddenCommand(id: axisID, hidden: hidden))
            case .image(let imageID):
                commands.append(SetItemVisibilityCommand(imageID: imageID, isHidden: hidden))
            }
        }
        guard !commands.isEmpty else { return }
        session.perform(CompositeCommand(
            title: hidden ? L("Hide Folder") : L("Show Folder"), commands: commands))
    }

    /// Whether an item row in the Items panel is currently selected in the viewport.
    func isItemSelected(_ key: DocumentItemKey) -> Bool {
        switch key {
        case .body(let id):
            return selection.contains(id) || (armedBooleanTool?.picked.contains(id) ?? false)
        case .sketch(let id):
            return activeSketch?.id == id
                || selectedModelSketchEntities.contains { $0.sketch.id == id }
        case .image(let id):
            return selectedImage?.id == id
        case .plane(let id):
            return selectedPlane?.id == id
        case .axis:
            return false
        }
    }

    /// Body row tap: the body joins what is picked, or leaves it when it is
    /// not all there is. A primitive picked alone opens dimension editing.
    /// While Union, Subtract or Intersect is armed the row picks for it.
    func selectItemBody(_ id: BodyID) {
        guard session.document.body(with: id) != nil else { return }
        if armedBooleanTool != nil {
            toggleBooleanBody(id)
            return
        }
        // Read before the cancels below: they drop an armed tool's picks.
        let picked = currentMixedState() ?? ([], MixedPick())
        if case .sketching = mode { finishSketch() }
        cancelTransientPicks()
        var bodies = picked.bodies
        if !bodies.contains(id) {
            bodies.insert(id)
        } else if bodies.count > 1 || !picked.pick.isEmpty {
            bodies.remove(id)
        }
        switchingSelection {
            cancelTool()
            selectedPlaneID = nil
            selectedImageID = nil
            settleMixedPick(bodies: bodies, pick: picked.pick, anchor: id)
        }
    }

    /// Items entry is distinct from dimension/history-driven sketch reopening.
    func selectItemSketch(_ id: SketchID) {
        guard session.document.sketches.contains(where: { $0.id == id }) else { return }
        switchingSelection {
            openItemSketch(id)
            guard let sketch = activeSketch, sketch.id == id else { return }
            selectedSketchPoints.removeAll()
            selectedSketchEntityIDs = Set(sketch.entities.map(\.id))
            itemSelectedSketchID = id
        }
    }

    /// Plane row tap: select the plane rather than doing nothing;
    /// Sketch then enters a new sketch on it.
    func selectItemPlane(_ id: ConstructionPlaneID) {
        guard session.document.planes.contains(where: { $0.id == id }) else { return }
        if case .sketching = mode { finishSketch() }
        cancelTransientPicks()
        cancelTool()
        selection.removeAll()
        selectedImageID = nil
        selectedSketchEntityIDs.removeAll()
        mode = .idle
        selectedPlaneID = id
    }

    /// Sketch row tap: enter sketch mode on it (hidden sketches render while
    /// active).
    /// `tool` is armed on entry: the double-tap reopen arms Line/Arc like a
    /// new sketch; the Items row, dimension and constraint entries pass nil,
    /// since they select or edit what is already there.
    /// `moveCamera: false` keeps the view where it is (a tap on a sketch line
    /// seen from a 3D angle).
    func openItemSketch(_ id: SketchID, arming tool: SketchTool? = nil, moveCamera: Bool = true) {
        guard let sketch = session.document.sketches.first(where: { $0.id == id }) else { return }
        if case .sketching(let current, _) = mode, current == id { return }
        if case .sketching = mode { finishSketch() }
        itemSelectedSketchID = nil
        selectedSketchEntityIDs.removeAll()
        cancelTransientPicks()
        cancelTool()
        selectedImageID = nil
        selection.removeAll()
        syncLineArcMode(for: tool)
        sketchConstructionMode = false
        sketchEntryKeepsCamera = !moveCamera
        mode = .sketching(id, tool: tool)
        sketchEntryKeepsCamera = false
        if moveCamera { cameraControl?.moveCameraHeadOn(to: sketch.plane) }
    }

    func setItemHidden(_ item: DocumentItemRef, hidden: Bool) {
        if hidden {
            switch item {
            case .body(let id): dropConstructionPicks(among: [.body(id)])
            case .plane(let id): dropConstructionPicks(among: [.plane(id)])
            case .sketch(let id): dropConstructionPicks(among: [.sketch(id)])
            }
        }
        session.perform(SetItemVisibilityCommand(item: item, isHidden: hidden))
    }

    func renameItem(_ item: DocumentItemRef, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let current: String?
        switch item {
        case .body(let id):
            current = session.document.body(with: id)?.name
        case .sketch(let id):
            current = session.document.sketches.first { $0.id == id }?.name
        case .plane:
            current = nil // planes are unnamed in v1
        }
        guard let current, !trimmed.isEmpty, trimmed != current else { return }
        session.perform(RenameItemCommand(item: item, before: current, after: trimmed))
    }

    func deleteItem(_ item: DocumentItemRef) {
        switch item {
        case .body(let id):
            dropConstructionPicks(among: [.body(id)])
            if toolContext?.sourceBody == id { cancelTool() }
            // Any transient pick may reference the body (rotate baseline,
            // pattern source, blend/shell preview, boolean/split target) —
            // cancel them ALL before deleting. The old conditional cancel
            // missed blend/shell and left a ghost preview of the deleted
            // body with the mode stuck (2026-08-25 review, S3); every
            // cancel is a no-op outside its own mode, so unconditional is
            // safe.
            cancelTransientPicks(keepingBooleanTool: true)
            pruneBooleanTool(removing: [id])
            session.deleteBodies([id]) { [weak self] in
                self?.session.save()
            }
            selection.remove(id)
            switch mode {
            case .editingPrimitive(let selected) where selected == id,
                 .selected(let selected) where selected == id,
                 .faceSelected(let selected) where selected == id:
                mode = .idle
            case .pickingSplitCutter(let target) where target == id,
                 .pickingImprintSketch(let target) where target == id:
                mode = .idle
            default:
                break
            }
            return
        case .sketch(let id):
            dropConstructionPicks(among: [.sketch(id)])
            if toolContext?.uses(id) == true { cancelTool() }
            if case .sketching(let active, _) = mode, active == id { finishSketch() }
            guard let command = DeleteSketchCommand(id: id, document: session.document) else { return }
            session.perform(command)
        case .plane(let id):
            guard let command = DeletePlaneCommand(id: id, document: session.document) else { return }
            dropConstructionPicks(among: [.plane(id)])
            session.perform(command)
        }
        session.save()
    }

    func setAxisHidden(_ id: ConstructionAxisID, hidden: Bool) {
        if hidden { dropConstructionPicks(among: [.axis(id)]) }
        session.perform(SetAxisHiddenCommand(id: id, hidden: hidden))
    }

    func renameAxis(_ id: ConstructionAxisID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let command = RenameAxisCommand(id: id, to: trimmed, document: session.document),
              command.before != trimmed
        else { return }
        session.perform(command)
    }

    func deleteAxis(_ id: ConstructionAxisID) {
        guard let command = DeleteAxisCommand(id: id, document: session.document) else { return }
        dropConstructionPicks(among: [.axis(id)])
        session.perform(command)
    }

    func zoomToAxis(_ id: ConstructionAxisID) {
        guard let axis = session.document.axes.first(where: { $0.id == id }) else { return }
        let (start, end) = axis.endpoints
        let lo = simd_min(start, end), hi = simd_max(start, end)
        cameraControl?.fitTo(bounds: (
            SIMD3(Float(lo.x), Float(lo.y), Float(lo.z)),
            SIMD3(Float(hi.x), Float(hi.y), Float(hi.z))
        ))
    }

    func zoomToItem(_ item: DocumentItemRef) {
        guard let bounds = itemBounds(item) else { return }
        cameraControl?.fitTo(bounds: bounds)
    }

    func itemBounds(_ item: DocumentItemRef) -> (min: SIMD3<Float>, max: SIMD3<Float>)? {
        var points: [SIMD3<Float>] = []
        switch item {
        case .body(let id):
            guard let body = session.document.body(with: id) else { return nil }
            let bounds = Self.worldBounds(of: body)
            return (
                SIMD3(Float(bounds.min.x), Float(bounds.min.y), Float(bounds.min.z)),
                SIMD3(Float(bounds.max.x), Float(bounds.max.y), Float(bounds.max.z))
            )
        case .sketch(let id):
            guard let sketch = session.document.sketches.first(where: { $0.id == id }) else {
                return nil
            }
            points = SketchTessellator.segments(for: sketch.entities, on: sketch.plane)
        case .plane(let id):
            guard let plane = session.document.planes.first(where: { $0.id == id }) else {
                return nil
            }
            let h = plane.size / 2
            points = [SIMD2(-h, -h), SIMD2(h, -h), SIMD2(h, h), SIMD2(-h, h)].map {
                (corner: SIMD2<Double>) -> SIMD3<Float> in
                let world = plane.plane.toWorld(corner)
                return SIMD3(Float(world.x), Float(world.y), Float(world.z))
            }
        }
        guard var lo = points.first else { return nil }
        var hi = lo
        for p in points {
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
        }
        return (lo, hi)
    }

    /// Debug hook (M3D_DEBUG_SEED): seed and select a box so automated
    /// screenshots can exercise selection/gizmo states. Compiled out of
    /// Release — the seed paths and their assets must not ship (2026-08-25
    /// review / readiness audit §5).
    func debugSeedIfRequested() {
        #if DEBUG
        // M3D_DEBUG_SEED_IMAGE (plan §B10 UI tests): seed a reference image
        // on the ground plane so the insert flow is testable without the
        // Photos/Files pickers. Left unselected — tests exercise tap-select.
        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_IMAGE"] != nil,
           session.document.images.isEmpty {
            insertImage(data: Self.debugSeedImagePNG, on: .ground)
            selectedImageID = nil
        }
        // M3D_DEBUG_SEED_CYLINDER: seed a circle extrude so screenshots show the
        // OCCT B-rep render path (a true smooth cylinder). Mirrors evalExtrude.
        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_CYLINDER"] != nil,
           session.document.bodies.isEmpty {
            var seedDoc = session.document
            let radius = 3.0
            let loop = (0..<48).map { i -> SIMD2<Double> in
                let a = Double(i) / 48 * 2 * .pi
                return SIMD2(cos(a), sin(a)) * radius
            }
            let profile = Profile(loop: loop, kind: .circle(center: .zero, radius: radius),
                                  sourceEntityIDs: [])
            let plane = SketchPlane.ground
            let solid = KernelOps.extrude(profile: profile, holes: [], in: plane,
                                          distance: 5, symmetric: false)
            var body = Body(name: "Cylinder", transform: .identity, primitive: nil,
                            euclidMesh: solid, revision: seedDoc.nextRevision())
            let z = OCCTKernel.extrudeZRange(distance: 5, symmetric: false)
            // `adoptBRep`, not just a smooth render mesh. This hook used to
            // call `cylinderRenderMesh` and stop there, which LOOKED like the
            // real extrude — same round cylinder on screen — while leaving
            // `brep` nil. Anything that asks the body for its analytic solid
            // (STEP export, an OCCT fillet, a boolean staying round) then
            // behaved differently under the seed than in the app, which is
            // the one thing a debug seed must never do.
            if let handle = OCCTKernel.extrudeShape(
                outerLoop: profile.loop,
                outerConic: OCCTKernel.ConicSpec(center: .zero, radius: radius),
                holes: [], zMin: z.zMin, zMax: z.zMax,
                origin: plane.origin, xAxis: plane.xAxis,
                yAxis: plane.yAxis, normal: plane.normal) {
                body.adoptBRep(handle)
            }
            body.material = BodyMaterialSpec.default
            session.perform(AddBodyCommand(body: body))
            return
        }

        // M3D_DEBUG_SEED_BOOLEAN: cylinder − offset cylinder, to show a BOOLEAN
        // result staying round through the OCCT source-of-truth path.
        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_BOOLEAN"] != nil,
           session.document.bodies.isEmpty {
            var seedDoc = session.document
            let plane = SketchPlane.ground
            func ring(_ r: Double, _ cx: Double) -> [SIMD2<Double>] {
                (0..<48).map { i in
                    let a = Double(i) / 48 * 2 * .pi
                    return SIMD2(cx + cos(a) * r, sin(a) * r)
                }
            }
            let za = OCCTKernel.extrudeZRange(distance: 5, symmetric: false)
            let bigProfile = Profile(loop: ring(3, 0), kind: .circle(center: .zero, radius: 3),
                                     sourceEntityIDs: [])
            let cutProfile = Profile(loop: ring(1.5, 2), kind: .circle(center: SIMD2(2, 0), radius: 1.5),
                                     sourceEntityIDs: [])
            let euclidBig = KernelOps.extrude(profile: bigProfile, holes: [], in: plane,
                                              distance: 5, symmetric: false)
            let euclidCut = KernelOps.extrude(profile: cutProfile, holes: [], in: plane,
                                              distance: 6, symmetric: false)
            let euclidResult = euclidBig.subtracting(euclidCut)
            if let a = OCCTKernel.extrudeShape(
                   outerLoop: bigProfile.loop,
                   outerConic: OCCTKernel.ConicSpec(center: .zero, radius: 3),
                   holes: [], zMin: za.zMin, zMax: za.zMax, origin: plane.origin,
                   xAxis: plane.xAxis, yAxis: plane.yAxis, normal: plane.normal),
               let b = OCCTKernel.extrudeShape(
                   outerLoop: cutProfile.loop,
                   outerConic: OCCTKernel.ConicSpec(center: SIMD2(2, 0), radius: 1.5),
                   holes: [], zMin: -0.5, zMax: 6, origin: plane.origin,
                   xAxis: plane.xAxis, yAxis: plane.yAxis, normal: plane.normal),
               let cut = OCCTKernel.boolean(a, b, op: 1) {
                var body = Body(name: "Boolean", transform: .identity, primitive: nil,
                                euclidMesh: euclidResult, revision: seedDoc.nextRevision())
                let m = OCCTKernel.renderMesh(from: cut)
                body.brep = cut
                body.render = RenderMesh(positions: m.positions, normals: m.normals, indices: m.indices)
                body.edges = FeatureEdgeExtractor.edges(from: body.render)
                body.material = BodyMaterialSpec.default
                session.perform(AddBodyCommand(body: body))
            }
            return
        }

        // M3D_DEBUG_SEED_PAIR: a 10 mm box inside a 30 mm one, neither
        // selected — two bodies for Views ▸ Accuracy Report… and Views ▸
        // Deviation Preview to compare (DeviationPreviewUITests).
        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_PAIR"] != nil,
           session.document.bodies.isEmpty {
            var seedDoc = session.document
            for (name, size) in [("Outer", 30.0), ("Inner", 10.0)] {
                let spec = PrimitiveSpec.box(width: size, depth: size, height: size)
                var body = Body(name: name, transform: .identity, primitive: nil,
                                euclidMesh: Euclid.Mesh.primitive(spec), revision: seedDoc.nextRevision())
                if let handle = OCCTKernel.primitiveShape(spec, placement: .identity) {
                    body.adoptBRep(handle)
                }
                body.material = BodyMaterialSpec.default
                session.perform(AddBodyCommand(body: body))
            }
            selection = []
            return
        }

        // M3D_DEBUG_SEED_PRIMBOOL: cylinder PRIMITIVE − box PRIMITIVE, proving a
        // MIXED boolean (both operands analytic via primitive breps) stays round.
        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_PRIMBOOL"] != nil,
           session.document.bodies.isEmpty {
            var seedDoc = session.document
            let cylSpec = PrimitiveSpec.cylinder(radius: 3, height: 5)
            let boxSpec = PrimitiveSpec.box(width: 3, depth: 3, height: 7)
            let boxPlacement = Transform3D(translation: SIMD3(3, -1, 0))
            var ebox = Euclid.Mesh.primitive(boxSpec)
            ebox = ebox.transformed(by: boxPlacement.euclid)
            let euclidResult = Euclid.Mesh.primitive(cylSpec).subtracting(ebox)
            if let a = OCCTKernel.primitiveShape(cylSpec, placement: .identity),
               let b = OCCTKernel.primitiveShape(boxSpec, placement: boxPlacement),
               let cut = OCCTKernel.boolean(a, b, op: 1) {
                var body = Body(name: "PrimBoolean", transform: .identity, primitive: nil,
                                euclidMesh: euclidResult, revision: seedDoc.nextRevision())
                let m = OCCTKernel.renderMesh(from: cut)
                body.brep = cut
                body.render = RenderMesh(positions: m.positions, normals: m.normals, indices: m.indices)
                body.edges = FeatureEdgeExtractor.edges(from: body.render)
                body.material = BodyMaterialSpec.default
                session.perform(AddBodyCommand(body: body))
            }
            return
        }

        // M3D_DEBUG_SEED_STEP: a stepped block — a low half (y ≤ 6) and a
        // high half (y ≤ 12). The canonical Replace Face subject (§4.12):
        // the low step's top face and the high step's top face are PARALLEL
        // and at different heights, which is exactly the pair the tool needs
        // and which no single-box seed can offer.
        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_STEP"] != nil,
           session.document.bodies.isEmpty {
            var seedDoc = session.document
            let lowSpec = PrimitiveSpec.box(width: 20, depth: 10, height: 6)
            let highSpec = PrimitiveSpec.box(width: 10, depth: 10, height: 12)
            let highPlacement = Transform3D(translation: SIMD3(5, 0, 0))
            var ehigh = Euclid.Mesh.primitive(highSpec)
            ehigh = ehigh.transformed(by: highPlacement.euclid)
            let euclidResult = Euclid.Mesh.primitive(lowSpec).union(ehigh)
            if let a = OCCTKernel.primitiveShape(lowSpec, placement: .identity),
               let b = OCCTKernel.primitiveShape(highSpec, placement: highPlacement),
               let fused = OCCTKernel.boolean(a, b, op: 0) {
                var body = Body(name: "Step", transform: .identity, primitive: nil,
                                euclidMesh: euclidResult, revision: seedDoc.nextRevision())
                // Unify, or the fuse's coplanar seams leave the block with
                // more faces than it has corners and the picks get confusing.
                body.adoptBRep(OCCTKernel.unified(fused))
                body.material = BodyMaterialSpec.default
                session.perform(AddBodyCommand(body: body))
            }
            return
        }

        // M3D_DEBUG_SEED_HOLE: a box with a through-hole — the canonical
        // Delete Face subject (§4.16), because the face worth deleting is the
        // hole's CYLINDRICAL wall, and no other seed has one.
        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_HOLE"] != nil,
           session.document.bodies.isEmpty {
            var seedDoc = session.document
            let boxSpec = PrimitiveSpec.box(width: 10, depth: 10, height: 6)
            let drillSpec = PrimitiveSpec.cylinder(radius: 2, height: 12)
            // Below the box and taller than it, so it punches clean through
            // and leaves exactly ONE cylindrical face.
            let drillPlacement = Transform3D(translation: SIMD3(0, -3, 0))
            var edrill = Euclid.Mesh.primitive(drillSpec)
            edrill = edrill.transformed(by: drillPlacement.euclid)
            let euclidResult = Euclid.Mesh.primitive(boxSpec).subtracting(edrill)
            if let a = OCCTKernel.primitiveShape(boxSpec, placement: .identity),
               let b = OCCTKernel.primitiveShape(drillSpec, placement: drillPlacement),
               let drilled = OCCTKernel.boolean(a, b, op: 1) {
                var body = Body(name: "Drilled", transform: .identity, primitive: nil,
                                euclidMesh: euclidResult, revision: seedDoc.nextRevision())
                body.adoptBRep(drilled)
                body.material = BodyMaterialSpec.default
                session.perform(AddBodyCommand(body: body))
            }
            return
        }

        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_FEATURE"] != nil,
           session.document.bodies.isEmpty,
           session.document.features.nodes.isEmpty {
            let node = FeatureNode(
                name: "Box",
                kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: .identity),
                outputBodyIDs: [BodyID()]
            )
            session.recordAndRebuild([node], title: "Box", mode: .inline)
            return
        }

        guard ProcessInfo.processInfo.environment["M3D_DEBUG_SEED"] != nil,
              session.document.bodies.isEmpty
        else { return }
        var document = session.document
        var body = Body(
            name: document.uniqueBodyName(base: "Box"),
            transform: .identity,
            primitive: .box(width: 4, depth: 4, height: 4),
            euclidMesh: .primitive(.box(width: 4, depth: 4, height: 4)),
            revision: document.nextRevision()
        )
        // M3D_DEBUG_SEED_TURNED: the box turned 30° about Y, for the
        // gizmo's Auto-Orient (spec §5.1).
        if ProcessInfo.processInfo.environment["M3D_DEBUG_SEED_TURNED"] != nil {
            body.transform.rotation = simd_quatd(angle: .pi / 6, axis: SIMD3(0, 1, 0))
        }
        // Seeded screenshots carry the default material explicitly (plan
        // §B15) — value-identical to the legacy look.
        body.material = .default
        session.perform(AddBodyCommand(body: body))
        selection = [body.id]
        mode = .editingPrimitive(body.id)
        #endif
    }

    /// The most recent feature node that produces `id` (last writer wins for a
    /// BodyID owned by several nodes, e.g. a boolean that modifies its target in
    /// place), or nil if `id` is a non-feature body (import / copy / seed).
    func featureNode(owning id: BodyID) -> FeatureNode? {
        session.producer(of: id)
    }

    /// A `ProfileRef` capturing the sketch loop (+ hole loops) so the extrude can
    /// re-detect the same region on rebuild; the centroid is the seed-point
    /// fallback when the entity ids don't uniquely match.
    func profileRef(profile: Profile, holes: [Profile], sketchID: SketchID) -> ProfileRef {
        ProfileRef(
            sketchID: sketchID,
            entityIDs: Array(profile.sourceEntityIDs),
            holeEntityIDs: holes.map { Array($0.sourceEntityIDs) },
            // A point INSIDE the region, not the vertex average: the seed is
            // what tells apart two regions bounded by the same entities
            // (`resolveProfile`), and a ring's or a C's centroid is not in it.
            seedPoint: profile.interiorPoint
        )
    }

    /// Build an `.extrude` feature node from the committing tool context, or nil
    /// when this isn't a sketch-profile extrude (face push/pull, revolve, sweep,
    /// loft — the latter three are tranche-2 features).
    func extrudeFeatureNode(
        context: ToolContext, boolean: BooleanIntent, outputBodyIDs: [BodyID]
    ) -> FeatureNode? {
        guard case .extrude(let distance) = context.kind,
              let sketchID = context.sketchID,
              !context.isFaceOperation
        else { return nil }
        let outer = profileRef(profile: context.profile, holes: context.holes, sketchID: sketchID)
        let extras = context.extraProfiles.map {
            profileRef(profile: $0.profile, holes: $0.holes, sketchID: sketchID)
        }
        return FeatureNode(
            name: L("Extrude"),
            kind: .extrude(
                profile: outer,
                plane: PlaneRef(source: .sketch(sketchID)),
                distance: Expr(value: distance),
                symmetric: context.symmetric,
                boolean: boolean,
                extraProfiles: extras
            ),
            outputBodyIDs: outputBodyIDs
        )
    }

    /// Build the history node for the committing tool, dispatching on
    /// `context.kind`: extrude (tranche 1) OR revolve / sweep / loft (tranche 2).
    /// Returns nil when the operation isn't a recordable sketch feature (face
    /// push/pull, or a builder's preconditions aren't met) — the
    /// caller then records no node rather than a broken one.
    func toolFeatureNode(
        context: ToolContext, boolean: BooleanIntent, outputBodyIDs: [BodyID]
    ) -> FeatureNode? {
        switch context.kind {
        case .extrude:
            return extrudeFeatureNode(
                context: context, boolean: boolean, outputBodyIDs: outputBodyIDs)
        case .revolve:
            return revolveFeatureNode(
                context: context, boolean: boolean, outputBodyIDs: outputBodyIDs)
        case .sweep:
            return sweepFeatureNode(
                context: context, boolean: boolean, outputBodyIDs: outputBodyIDs)
        case .loft:
            return loftFeatureNode(
                context: context, boolean: boolean, outputBodyIDs: outputBodyIDs)
        }
    }

    /// Build a `.revolve` feature node from the committing tool context. The
    /// axis is the `RevolveAxis` captured in `context.kind` (sketch-plane-local),
    /// recorded as an explicit axis so replay is deterministic; nil for a
    /// non-revolve context or a face operation with no sketch.
    func revolveFeatureNode(
        context: ToolContext, boolean: BooleanIntent, outputBodyIDs: [BodyID]
    ) -> FeatureNode? {
        guard case .revolve(let axis, let angle, let elevation) = context.kind,
              let sketchID = context.sketchID
        else { return nil }
        let outer = profileRef(profile: context.profile, holes: context.holes, sketchID: sketchID)
        return FeatureNode(
            name: L("Revolve"),
            kind: .revolve(
                profile: outer,
                plane: PlaneRef(source: .sketch(sketchID)),
                axis: AxisRef(source: .explicit(axis)),
                angle: Expr(value: angle),
                boolean: boolean,
                // A flat revolve records none, as before elevation existed.
                elevation: elevation == 0 ? nil : Expr(value: elevation)
            ),
            outputBodyIDs: outputBodyIDs
        )
    }

    /// Build a `.sweep` feature node: the armed profile swept along the world-
    /// space polyline spine captured in `context.kind`. Nil for a non-sweep
    /// context or one lacking a sketch.
    func sweepFeatureNode(
        context: ToolContext, boolean: BooleanIntent, outputBodyIDs: [BodyID]
    ) -> FeatureNode? {
        guard case .sweep(let spine, let design) = context.kind,
              let sketchID = context.sketchID
        else { return nil }
        let outer = profileRef(profile: context.profile, holes: context.holes, sketchID: sketchID)
        return FeatureNode(
            name: L("Sweep"),
            kind: .sweep(
                profile: outer,
                plane: PlaneRef(source: .sketch(sketchID)),
                spine: spine.map { PointWrapper($0) },
                boolean: boolean,
                helix: nil,
                design: design
            ),
            outputBodyIDs: outputBodyIDs
        )
    }

    /// Build a `.loft` feature node from the Loft tool's design (its
    /// sections' refs and end settings). Nil unless the context is a loft
    /// with the >= 2 sections the evaluator requires.
    func loftFeatureNode(
        context: ToolContext, boolean: BooleanIntent, outputBodyIDs: [BodyID]
    ) -> FeatureNode? {
        guard case .loft(let design) = context.kind, design.sections.count >= 2 else { return nil }
        return FeatureNode(
            name: L("Loft"),
            kind: .designedLoft(design, boolean: boolean),
            outputBodyIDs: outputBodyIDs
        )
    }

    /// Translate the interactive `PatternState` into the persisted `PatternSpec`.
    /// `axis` is the world direction (linear) / rotation axis (circular);
    /// `count` is total instances incl. the original; `totalAngle` is stored in
    /// RADIANS (the state carries degrees); `rotateInstances` matches the live
    /// circular transform call (always true). Used both when recording a pattern
    /// commit and — via the panel edit API — when rebuilding a spec field-by-field.
    func patternSpec(from state: PatternState) -> PatternSpec {
        // Resolve the construction axis HERE rather than storing its id: the
        // spec is replayed by the feature graph, which has no view model, and
        // baking the line keeps a rebuild working after the axis is deleted.
        let line = patternAxisLine(state)
        let kind: PatternSpec.Kind
        switch state.kind {
        case .linear: kind = .linear
        case .circular: kind = .circular
        case .alongPath: kind = .alongPath
        }
        return PatternSpec(
            kind: kind,
            axis: line.direction,
            center: line.center,
            count: state.count,
            spacing: state.spacing,
            totalAngle: state.totalAngle * .pi / 180,
            rotateInstances: state.rotateInstances
        )
    }

    /// A `FaceRef` pinning the pushed planar face by geometric signature, in the
    /// source body's LOCAL space (matching `SignatureNaming`, which resolves
    /// against `body.render`). Nil if the selected face isn't a recoverable
    /// planar patch.
    func pushPullFaceRef(
        context: ToolContext, source: Body, creator: FeatureID
    ) -> FaceRef? {
        guard let seed = context.faceTriangles.first,
              let face = FaceTopology.planarFace(in: source.render, seedTriangle: seed)
        else { return nil }
        let n = SIMD3<Double>(Double(face.normal.x), Double(face.normal.y), Double(face.normal.z))
        let centroid = face.origin
        var area = abs(Profile.signedArea(face.outline))
        for hole in face.holes { area -= abs(Profile.signedArea(hole)) }
        let signature = FaceSignature(
            kind: .planar, normal: n, centroid: centroid,
            area: max(area, 0), planeOffset: simd_dot(n, centroid))
        // Role is only a resolve tiebreak; box faces get a precise role, others
        // fall back to derived (signature alone still resolves above threshold).
        let role: FaceRole
        if case .primitive(let spec, _)? = session.document.features.node(creator)?.kind,
           case .box = spec {
            role = .boxFace(Self.boxFace(for: n))
        } else {
            role = .derived(index: 0)
        }
        return FaceRef(
            body: BodyRef(producer: creator, bodyID: source.id),
            creator: creator, role: role, signature: signature,
            elementName: mintElementName(body: source, triangle: seed))
    }

    /// The kernel-history name of the face containing `triangle` on `body`,
    /// read from the last APPLIED rebuild's face tables
    /// (TOPO_NAMING_HISTORY_DESIGN step 4). Nil is normal — a fresh load, a
    /// mesh-path body, an unnamed face — and mints a legacy ref. The
    /// revision guard is what makes this safe: live tools replace bodies
    /// without re-evaluating, and a name looked up in a table describing an
    /// OLDER render would be WRONG, which is worse than none.
    func mintElementName(body: Body, triangle: Int?) -> ElementName? {
        guard let triangle,
              session.lastNamingRevisions[body.id] == body.meshRevision
        else { return nil }
        return session.lastFaceTables[body.id]?.entries
            .first { $0.triangles.contains(triangle) }?.elementName
    }

    /// The signed ±X/±Y/±Z box face a normal points most strongly along.
    static func boxFace(for n: SIMD3<Double>) -> BoxFace {
        let ax = abs(n.x), ay = abs(n.y), az = abs(n.z)
        if ax >= ay && ax >= az { return n.x >= 0 ? .px : .nx }
        if ay >= az { return n.y >= 0 ? .py : .ny }
        return n.z >= 0 ? .pz : .nz
    }

    /// The editable options of a feature kind, in display order.
    static func options(of kind: FeatureKind) -> [FeatureOption] {
        switch kind {
        case let .extrude(_, _, _, symmetric, _, _), let .draftExtrude(_, _, _, _, symmetric, _):
            return [FeatureOption(key: .symmetric, label: L("Symmetric"), value: .toggle(symmetric))]
        case let .mirror(_, _, keepOriginal):
            return [FeatureOption(key: .keepOriginal, label: L("Keep original"), value: .toggle(keepOriginal))]
        case let .boolean(booleanKind, _, _, _):
            let selected = booleanKindChoices.first { $0.kind == booleanKind }?.label ?? L("Union")
            return [FeatureOption(key: .booleanKind, label: L("Type"),
                                  value: .choice(selected: selected, choices: booleanKindChoices.map(\.label)))]
        case let .sweep(_, _, _, _, _, design?):
            return [
                FeatureOption(key: .sweepPosition, label: L("Profile Position"),
                              value: .choice(selected: design.position.title,
                                             choices: SweepPosition.allCases.map(\.title))),
                FeatureOption(key: .sweepOrientation, label: L("Orientation"),
                              value: .choice(selected: design.orientation.title,
                                             choices: SweepOrientation.allCases.map(\.title))),
                FeatureOption(key: .sweepCorner, label: L("Corner Type"),
                              value: .choice(selected: design.corner.title,
                                             choices: SweepCorner.allCases.map(\.title))),
            ]
        case let .loft(sections, _, design):
            return loftOptions(loftDesign(sections: sections, design: design))
        default:
            return []
        }
    }

    /// The editable scalars of a feature kind, in display order.
    static func scalars(of kind: FeatureKind) -> [FeatureScalar] {
        switch kind {
        case let .extrude(_, _, distance, _, _, _):
            return [FeatureScalar(key: .primary, label: L("Distance"), unit: "mm", value: distance.value)]
        case let .pushPull(_, distance, _):
            return [FeatureScalar(key: .primary, label: L("Distance"), unit: "mm", value: distance.value)]
        case let .offsetFace(_, _, distance):
            return [FeatureScalar(key: .primary, label: L("Distance"), unit: "mm", value: distance.value)]
        case let .blendRadius(_, _, radius):
            return [FeatureScalar(key: .primary, label: L("Radius"), unit: "mm", value: radius.value)]
        case let .draftExtrude(_, _, distance, taperAngle, _, _):
            return [
                FeatureScalar(key: .primary, label: L("Distance"), unit: "mm", value: distance.value),
                FeatureScalar(key: .taperAngle, label: L("Draft"), unit: "°", value: taperAngle.value),
            ]
        case let .revolve(_, _, _, angle, _, elevation):
            return [
                FeatureScalar(key: .primary, label: L("Angle"), unit: "°", value: angle.value),
                FeatureScalar(key: .elevation, label: L("Elevation"), unit: "mm",
                              value: elevation?.value ?? 0),
            ]
        case let .sweep(_, _, _, _, _, design?):
            return [
                FeatureScalar(key: .twist, label: L("Twist"), unit: "°", value: design.twist.value),
                FeatureScalar(key: .endScale, label: L("Scale"), unit: "×", value: design.scale.value),
            ]
        case let .loft(sections, _, design):
            return loftScalars(loftDesign(sections: sections, design: design))
        case let .chamfer(_, _, setback):
            return [FeatureScalar(key: .primary, label: L("Setback"), unit: "mm", value: setback.value)]
        case let .fillet(_, _, radius):
            return [FeatureScalar(key: .primary, label: L("Radius"), unit: "mm", value: radius.value)]
        case let .shell(_, _, thickness, _):
            return [FeatureScalar(key: .primary, label: L("Thickness"), unit: "mm", value: thickness.value)]
        case let .scaleFace(_, factor):
            return [FeatureScalar(key: .primary, label: L("Factor"), unit: "×", value: factor.value)]
        case let .rotateFace(_, angle, _):
            return [FeatureScalar(key: .rotateAngle, label: L("Angle"), unit: "°",
                                  value: angle.value * 180 / Double.pi)]
        case let .rotateAroundAxis(design):
            return [FeatureScalar(key: .primary, label: L("Angle"), unit: "°",
                                  value: design.angle.value)]
        default:
            return []
        }
    }

    /// Append a new document variable with a unique default name ("var1",
    /// "var2", …) and expression "0", then re-resolve + fan out to dependents.
    /// The dimension pad's "Create …" action (offered
    /// as `Create "length1 = 440.1136"` right in the value field): mint a variable
    /// holding `expression` and hand back its name so the field can reference
    /// it. Returns nil if the expression will not evaluate.
    @discardableResult
    func createVariable(holding expression: String,
                        preferredName: String) -> String? {
        guard ExpressionEvaluator.evaluate(
            expression, variables: session.variableValues()) != nil else { return nil }
        let existing = Set(session.document.variables.map(\.name))
        var name = preferredName
        var index = 1
        while existing.contains(name) || !VariableTable.isValidName(name) {
            index += 1
            name = "\(preferredName)\(index)"
        }
        let variable = Variable(name: name, expression: expression, value: 0)
        session.perform(AddVariableCommand(variable: variable))
        prepareForHistoryChange()
        session.variablesDidChange { [weak self] in
            self?.session.save()
        }
        return name
    }

    func addVariable() {
        let existing = Set(session.document.variables.map { $0.name })
        var index = existing.count + 1
        var name = "var\(index)"
        while existing.contains(name) {
            index += 1
            name = "var\(index)"
        }
        let variable = Variable(name: name, expression: "0", value: 0)
        session.perform(AddVariableCommand(variable: variable))
        prepareForHistoryChange()
        session.variablesDidChange { [weak self] in
            self?.session.save()
        }
    }

    /// Edit a variable's name and/or expression. The name is validated via
    /// `VariableTable.isValidName`; an invalid name sets `errorMessage` and
    /// makes no change. On success re-resolves the table and rebuilds every
    /// dependent feature/sketch formula.
    func setVariable(_ id: VariableID, name: String, expression: String) {
        guard let before = session.document.variables.first(where: { $0.id == id }) else { return }
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        guard VariableTable.isValidName(trimmedName) else {
            errorMessage = L("\"\(name)\" isn't a valid variable name.")
            return
        }
        // Uniqueness was unchecked: renaming `b` onto an existing `a` was
        // accepted, `b` then resolved to 0 as a duplicate, and every formula
        // that said `b` silently started reading `a`'s value instead
        // (2026-08-25 review round 4).
        guard !session.document.variables.contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
        }) else {
            errorMessage = L("A variable named \"\(trimmedName)\" already exists.")
            return
        }
        guard before.name != trimmedName || before.expression != expression else { return }
        var after = before
        after.name = trimmedName
        after.expression = expression
        session.perform(EditVariableCommand(before: before, after: after))
        prepareForHistoryChange()
        session.variablesDidChange { [weak self] in
            self?.session.save()
        }
    }

    /// Remove a variable, preserving its creation-order index for undo, then
    /// re-resolve + rebuild dependents (formulas that referenced it error to 0).
    func deleteVariable(_ id: VariableID) {
        guard let index = session.document.variables.firstIndex(where: { $0.id == id }) else { return }
        let variable = session.document.variables[index]
        session.perform(RemoveVariableCommand(index: index, variable: variable))
        prepareForHistoryChange()
        session.variablesDidChange { [weak self] in
            self?.session.save()
        }
    }

    /// Fuzzy results for the launcher, drawn ONLY from commands `runCommand`
    /// can actually perform (see `CommandRegistry.launchableCommands`).
    func commandSearchResults(for query: String) -> [AppCommand] {
        commandRegistry.search(query, in: CommandRegistry.launchableCommands)
    }

    /// Open the launcher, optionally pre-typed with `seed`.
    func openCommandSearch(seed: String = "") {
        commandSearchSeed = seed
        commandSearchActive = true
    }

    func closeCommandSearch() {
        commandSearchActive = false
        commandSearchSeed = ""
    }

    /// Run a command chosen from the launcher.
    ///
    /// Returns false when the command is real but not applicable right now (a
    /// sketch tool with no sketch open, a boolean with nothing selected) — the
    /// launcher stays up and says so, rather than closing on a keystroke that
    /// did nothing.
    @discardableResult
    func runCommandFromSearch(_ id: String) -> Bool {
        // Picking a result is an explicit command, not another bare key.
        guard runCommand(id, honoringSingleKeyAction: false) else { return false }
        closeCommandSearch()
        return true
    }

    func toggleHistoryFilter(_ filter: HistoryFilter) {
        if historyFilters.contains(filter) { historyFilters.remove(filter) } else { historyFilters.insert(filter) }
    }

    /// Whether a filter can apply right now (Isolated Items needs an isolate,
    /// Related to Selection a selection).
    func historyFilterAvailable(_ filter: HistoryFilter) -> Bool {
        switch filter {
        case .variables: return true
        case .isolatedItems: return isolatedBodyIDs != nil
        case .relatedToSelection: return !selection.isEmpty
        }
    }

    func historyFilterMatches(_ node: FeatureNode) -> Bool {
        for filter in historyFilters where historyFilterAvailable(filter) {
            switch filter {
            case .variables:
                if DocumentSession.formulas(of: node.kind).isEmpty { return false }
            case .isolatedItems:
                if let isolated = isolatedBodyIDs, isolated.isDisjoint(with: session.bodyIDs(madeBy: node)) { return false }
            case .relatedToSelection:
                if selection.isDisjoint(with: session.bodyIDs(madeBy: node)) { return false }
            }
        }
        return true
    }

    /// Item ▸ Show Hidden Bodies: one undo step.
    func showHiddenBodies() {
        let hidden = session.document.bodies.filter(\.isHidden)
        guard !hidden.isEmpty else { return }
        session.perform(CompositeCommand(title: L("Show Hidden Bodies"), commands: hidden.map {
            SetItemVisibilityCommand(item: .body($0.id), isHidden: false)
        }))
        session.save()
    }

    /// Item ▸ Invert Body Visibility: shown bodies hide, hidden ones show.
    func invertBodyVisibility() {
        let bodies = session.document.bodies
        guard !bodies.isEmpty else { return }
        // A body that hides leaves the selection, and an edit on it ends.
        let hiding = Set(bodies.filter { !$0.isHidden }.map(\.id))
        dropConstructionPicks(among: hiding.map { .body($0) })
        if !hiding.isDisjoint(with: selection) || toolContext.map({ $0.sourceBody.map(hiding.contains) ?? false }) == true {
            cancelTool()
            selection.subtract(hiding)
            let editedBody: BodyID? = {
                switch mode {
                case .selected(let id), .editingPrimitive(let id), .faceSelected(let id): return id
                default: return nil
                }
            }()
            if let editedBody, hiding.contains(editedBody) { mode = .idle }
        }
        session.perform(CompositeCommand(title: L("Invert Body Visibility"), commands: bodies.map {
            SetItemVisibilityCommand(item: .body($0.id), isHidden: !$0.isHidden)
        }))
        session.save()
    }

    func echoKeys(_ text: String) {
        keyEchoCounter += 1
        keyEcho = (text, keyEchoCounter)
    }

    /// The overlay clears an echo once it has shown for a moment.
    func clearKeyEcho(_ id: Int) {
        if keyEcho?.id == id { keyEcho = nil }
    }

    /// Item ▸ Reveal in Items Sidebar: open Items on the selection.
    func revealInItems() {
        itemsRevealRequest += 1
    }

    /// Roll the history back to just after `id`, so the target node still
    /// evaluates but everything after it is suppressed. Rolled-back nodes'
    /// bodies disappear, so clean up selection/mode the same way undo/redo do.
    func rollbackToFeature(_ id: FeatureID) {
        guard let idx = session.document.features.index(of: id) else { return }
        prepareForHistoryChange()
        session.setRollback(idx + 1) { [weak self] in
            self?.sanitizeAfterHistoryChange()
            self?.session.save()
        }
    }

    /// Keep only the first `cut` steps built, wherever History's bar was left;
    /// past the last step is the latest state.
    func rollBack(toCut cut: Int, then: (@MainActor () -> Void)? = nil) {
        prepareForHistoryChange()
        let count = session.document.features.nodes.count
        session.setRollback(cut >= count ? nil : max(cut, 0)) { [weak self] in
            self?.sanitizeAfterHistoryChange()
            self?.session.save()
            then?()
        }
    }

    /// Clear the rollback marker, returning the model to its latest state
    /// (all nodes active). Newly restored bodies don't invalidate selection,
    /// but sanitize anyway for symmetry/safety.
    func clearRollback() {
        prepareForHistoryChange()
        session.setRollback(nil) { [weak self] in
            self?.sanitizeAfterHistoryChange()
            self?.session.save()
        }
    }

    /// Select the bodies a feature owns, reusing the normal body-selection state.
    func selectFeature(_ id: FeatureID) {
        guard let node = session.document.features.node(id) else { return }
        let ids = session.bodyIDs(madeBy: node).filter { session.document.body(with: $0) != nil }
        guard !ids.isEmpty else { return }
        cancelTool()
        selection = Set(ids)
        if ids.count == 1, let first = ids.first {
            mode = .selected(first)
        }
    }

    /// Rename a history node (and its output bodies, so the Items panel stays in
    /// sync) in one undo step.
    func renameFeature(_ id: FeatureID, to newName: String) {
        guard let node = session.document.features.node(id), node.name != newName else { return }
        var commands: [DocumentCommand] = [
            RenameFeatureCommand(featureID: id, before: node.name, after: newName)
        ]
        for bodyID in session.bodyIDs(madeBy: node) {
            guard let name = session.document.body(with: bodyID)?.name
                ?? session.document.removedBodyNames[bodyID] else { continue }
            commands.append(RenameItemCommand(item: .body(bodyID), before: name, after: newName))
        }
        session.perform(commands.count == 1
            ? commands[0]
            : CompositeCommand(title: L("Rename"), commands: commands))
        session.save()
    }

    /// Delete a history node and rebuild everything downstream in one undo step.
    func deleteFeature(_ id: FeatureID) {
        prepareForHistoryChange()
        // The deleted node's bodies are gone: a blend/shell pick or tool
        // context still holding one would keep drawing a ghost preview in a
        // stuck mode — the Items-panel bug, reachable from History too
        // (2026-08-25 review round 2).
        session.deleteFeature(id) { [weak self] in
            self?.sanitizeAfterHistoryChange()
            self?.session.save()
        }
    }

    /// Suppress / un-suppress a history node and rebuild downstream.
    func setFeatureSuppressed(_ id: FeatureID, _ value: Bool) {
        prepareForHistoryChange()
        session.setSuppressed(id, value) { [weak self] in
            self?.sanitizeAfterHistoryChange()
            self?.session.save()
        }
    }

    /// Drag-reorder a history node to a new position and rebuild downstream.
    func moveFeature(_ id: FeatureID, to newIndex: Int) {
        prepareForHistoryChange()
        session.moveFeature(id, to: newIndex) { [weak self] in
            self?.sanitizeAfterHistoryChange()
            self?.session.save()
        }
    }

    /// Fit the camera to the world AABB of a feature's output bodies.
    func zoomToFeature(_ id: FeatureID) {
        guard let node = session.document.features.node(id) else { return }
        var lo = SIMD3<Float>(repeating: .infinity)
        var hi = -lo
        var found = false
        for bodyID in session.bodyIDs(madeBy: node) {
            guard let body = session.document.body(with: bodyID) else { continue }
            let bounds = Self.worldBounds(of: body)
            lo = simd_min(lo, SIMD3(Float(bounds.min.x), Float(bounds.min.y), Float(bounds.min.z)))
            hi = simd_max(hi, SIMD3(Float(bounds.max.x), Float(bounds.max.y), Float(bounds.max.z)))
            found = true
        }
        guard found else { return }
        cameraControl?.fitTo(bounds: (lo, hi))
    }

    /// Edit a feature's primary scalar (extrude/push-pull distance, revolve
    /// angle) and rebuild downstream via the session's `EditFeatureCommand` path.
    func editFeatureDistance(_ id: FeatureID, _ value: Double) {
        guard let node = session.document.features.node(id),
              let after = Self.kind(node.kind, replacingScalar: value)
        else { return }
        prepareForHistoryChange()
        session.editFeature(id, to: after) { [weak self] in
            self?.session.save()
        }
    }

    /// Edit one of a feature's scalars by key (History row fields). The
    /// primary scalar is `editFeatureDistance`; the draft extrude's taper
    /// angle (degrees) is the one kind with a second scalar.
    func editFeatureScalar(_ id: FeatureID, key: FeatureScalarKey, value: Double) {
        switch key {
        case .primary:
            editFeatureDistance(id, value)
        case .taperAngle:
            guard let node = session.document.features.node(id),
                  case let .draftExtrude(profile, plane, distance, taperAngle, symmetric, boolean) = node.kind,
                  taperAngle.value != value
            else { return }
            prepareForHistoryChange()
            session.editFeature(id, to: .draftExtrude(
                profile: profile, plane: plane, distance: distance,
                taperAngle: Expr(value: value), symmetric: symmetric, boolean: boolean)) { [weak self] in
                self?.session.save()
            }
        case .elevation:
            guard let node = session.document.features.node(id),
                  let after = Self.revolveKind(node.kind, editing: .elevation, to: Expr(value: value))
            else { return }
            prepareForHistoryChange()
            session.editFeature(id, to: after) { [weak self] in
                self?.session.save()
            }
        case .twist, .endScale:
            editSweepDesign(id) { design in
                if key == .twist { design.twist = Expr(value: value) } else { design.scale = Expr(value: value) }
            }
        case .loftStartMagnitude:
            setLoftMagnitude(id, .start, value)
        case .loftEndMagnitude:
            setLoftMagnitude(id, .end, value)
        case .rotateAngle:
            guard let node = session.document.features.node(id),
                  case let .rotateFace(face, angle, axis) = node.kind
            else { return }
            let radians = value * Double.pi / 180
            guard abs(radians - angle.value) > 1e-12 else { return }
            prepareForHistoryChange()
            session.editFeature(id, to: .rotateFace(face: face, angle: Expr(value: radians), axis: axis)) { [weak self] in
                self?.session.save()
            }
        }
    }

    /// Flip one of a feature's Bool options (History row toggles). A key the
    /// kind does not have, or a value it already has, changes nothing.
    func setFeatureOption(_ id: FeatureID, key: FeatureOptionKey, toggle on: Bool) {
        guard let node = session.document.features.node(id) else { return }
        if key == .loftPeriodic, case .loft = node.kind {
            return editLoftDesign(id) { $0.periodic = on }
        }
        let after: FeatureKind
        switch (key, node.kind) {
        case let (.symmetric, .extrude(profile, plane, distance, symmetric, boolean, extras)):
            guard symmetric != on else { return }
            after = .extrude(profile: profile, plane: plane, distance: distance,
                             symmetric: on, boolean: boolean, extraProfiles: extras)
        case let (.symmetric, .draftExtrude(profile, plane, distance, taperAngle, symmetric, boolean)):
            guard symmetric != on else { return }
            after = .draftExtrude(profile: profile, plane: plane, distance: distance,
                                  taperAngle: taperAngle, symmetric: on, boolean: boolean)
        case let (.keepOriginal, .mirror(body, plane, keepOriginal)):
            guard keepOriginal != on else { return }
            after = .mirror(body: body, plane: plane, keepOriginal: on)
        default:
            return
        }
        prepareForHistoryChange()
        session.editFeature(id, to: after) { [weak self] in
            self?.session.save()
        }
    }

    /// Change a recorded sweep's settings; nothing happens when they end up
    /// the same or the node is not a sweep with settings.
    private func editSweepDesign(_ id: FeatureID, _ change: (inout SweepDesign) -> Void) {
        guard case let .sweep(profile, plane, spine, boolean, helix, before?)?
                = session.document.features.node(id)?.kind else { return }
        var after = before
        change(&after)
        guard after != before else { return }
        prepareForHistoryChange()
        session.editFeature(id, to: .sweep(profile: profile, plane: plane, spine: spine, boolean: boolean,
                                           helix: helix, design: after)) { [weak self] in
            self?.session.save()
        }
    }

    /// Pick one of a feature's choice options by its label (History row
    /// menus): a boolean node's type (its operands are kept), or a sweep's
    /// settings.
    func setFeatureOption(_ id: FeatureID, key: FeatureOptionKey, choice: String) {
        switch key {
        case .sweepPosition:
            guard let picked = SweepPosition.allCases.first(where: { $0.title == choice }) else { return }
            return editSweepDesign(id) { $0.position = picked }
        case .sweepOrientation:
            guard let picked = SweepOrientation.allCases.first(where: { $0.title == choice }) else { return }
            return editSweepDesign(id) { $0.orientation = picked }
        case .sweepCorner:
            guard let picked = SweepCorner.allCases.first(where: { $0.title == choice }) else { return }
            return editSweepDesign(id) { $0.corner = picked }
        case .loftStartContinuity:
            return setLoftContinuity(id, .start, title: choice)
        case .loftEndContinuity:
            return setLoftContinuity(id, .end, title: choice)
        case .symmetric, .keepOriginal, .booleanKind, .loftPeriodic: break
        }
        guard key == .booleanKind,
              let node = session.document.features.node(id),
              case let .boolean(current, _, _, _) = node.kind,
              let picked = Self.booleanKindChoices.first(where: { $0.label == choice })?.kind,
              picked != current,
              let retyped = Self.retypedBooleanStep(node.kind, to: picked, outputs: node.outputBodyIDs)
        else { return }
        prepareForHistoryChange()
        session.editFeature(id, to: retyped.kind, outputs: retyped.outputs) { [weak self] in
            self?.session.save()
        }
    }

    /// The same feature kind with its primary scalar replaced, or nil if it has
    /// none (primitive/boolean/etc. aren't distance-editable in the panel).
    static func kind(_ kind: FeatureKind, replacingScalar value: Double) -> FeatureKind? {
        Self.kind(kind, replacingExpr: Expr(value: value))
    }

    /// A revolve with its angle (`.primary`) or elevation (`.elevation`)
    /// replaced, or nil when `kind` is not a revolve, the key is neither, or
    /// nothing would change. A flat revolve (elevation nil or 0) cannot turn
    /// past ±360°, so its angle is clamped there, and a clamped angle becomes
    /// a plain value (its formula no longer describes it). Setting elevation
    /// to 0 stores nil and clamps the angle the same way; an in-range formula
    /// angle keeps its formula. With elevation the angle passes through:
    /// `RevolveValidity` reports what cannot be built. Everything else on the
    /// node rides along.
    static func revolveKind(_ kind: FeatureKind, editing key: FeatureScalarKey,
                            to expr: Expr) -> FeatureKind? {
        guard case let .revolve(profile, plane, axis, angle, boolean, elevation) = kind else { return nil }
        func clamped(_ a: Expr) -> Expr {
            abs(a.value) > 360 ? Expr(value: a.value < 0 ? -360 : 360) : a
        }
        var newAngle = angle, newElevation = elevation
        switch key {
        case .primary:
            let flat = (elevation?.value ?? 0) == 0
            newAngle = flat ? clamped(expr) : expr
        case .elevation:
            if expr.value == 0 {
                newElevation = nil
                newAngle = clamped(angle)
            } else {
                newElevation = expr
            }
        default:
            return nil
        }
        guard newAngle != angle || newElevation != elevation else { return nil }
        return .revolve(profile: profile, plane: plane, axis: axis, angle: newAngle,
                        boolean: boolean, elevation: newElevation)
    }

    /// The same feature kind with its primary scalar `Expr` (value + optional
    /// parametric `formula`) replaced, or nil if it has none. Phase D: lets a
    /// distance/angle carry a formula that re-evaluates when variables change.
    static func kind(_ kind: FeatureKind, replacingExpr expr: Expr) -> FeatureKind? {
        switch kind {
        case let .extrude(profile, plane, _, symmetric, boolean, extras):
            return .extrude(
                profile: profile, plane: plane, distance: expr,
                symmetric: symmetric, boolean: boolean, extraProfiles: extras)
        case let .pushPull(face, _, mode):
            return .pushPull(face: face, distance: expr, mode: mode)
        case let .offsetFace(body, faces, _):
            return .offsetFace(body: body, faces: faces, distance: expr)
        case let .blendRadius(body, faces, _):
            return .blendRadius(body: body, faces: faces, radius: expr)
        case .revolve:
            return revolveKind(kind, editing: .primary, to: expr)
        case let .chamfer(body, edges, _):
            return .chamfer(body: body, edges: edges, setback: expr)
        case let .fillet(body, edges, _):
            return .fillet(body: body, edges: edges, radius: expr)
        case let .shell(body, openFaces, _, corner):
            return .shell(body: body, openFaces: openFaces, thickness: expr, corner: corner)
        case let .draftExtrude(profile, plane, _, taperAngle, symmetric, boolean):
            return .draftExtrude(
                profile: profile, plane: plane, distance: expr,
                taperAngle: taperAngle, symmetric: symmetric, boolean: boolean)
        case let .scaleFace(face, _):
            return .scaleFace(face: face, factor: expr)
        case let .rotateAroundAxis(design):
            var next = design
            next.angle = expr
            return .rotateAroundAxis(design: next)
        // `.rotateFace` is deliberately absent: its Expr is radians while every
        // caller here speaks the user's units — `editFeatureScalar(.rotateAngle)`
        // converts from degrees.
        default:
            return nil
        }
    }

    /// Edit a feature's primary scalar from RAW TEXT that may reference document
    /// variables / functions (Phase D). Evaluates against the current variable
    /// values; on parse failure sets `errorMessage` and makes no change. The
    /// `formula` is stored only when the text references an identifier
    /// (variable or function) — a plain number stores `formula: nil` so it
    /// never re-evaluates. The evaluated value is stored directly (no unit
    /// conversion), matching `editFeatureDistance`.
    func editFeatureExpr(_ id: FeatureID, text: String) {
        guard let node = session.document.features.node(id) else { return }
        guard let value = ExpressionEvaluator.evaluate(text, variables: session.variableValues()) else {
            errorMessage = L("Couldn't read \"\(text)\" as a number.")
            return
        }
        let formula = ExpressionEvaluator.identifiers(in: text).isEmpty ? nil : text
        guard let after = Self.kind(node.kind, replacingExpr: Expr(value: value, formula: formula)) else { return }
        prepareForHistoryChange()
        session.editFeature(id, to: after) { [weak self] in
            self?.session.save()
        }
    }

    /// The current `PatternSpec` of a `.pattern` node, or nil if `id` isn't a
    /// pattern (the three panel edit APIs all rebuild from this base spec).
    func patternSpec(of id: FeatureID) -> PatternSpec? {
        guard let node = session.document.features.node(id),
              case let .pattern(_, spec, _, _) = node.kind else { return nil }
        return spec
    }

    /// The largest count a one-direction or circular step may take, so its
    /// bodies × positions stay within the pattern limit.
    func patternMaxCount(_ id: FeatureID) -> Int {
        guard case let .pattern(_, _, extras, _)? = session.document.features.node(id)?.kind else {
            return PatternKit.maxPatternResult
        }
        return PatternKit.maxQuantity(forDirection: 0, of: [], bodyCount: 1 + (extras?.count ?? 0))
    }

    /// History-panel edit: change a pattern's total instance count (incl. the
    /// original). Rebuilds the full spec with the one field changed and routes
    /// through `session.editPatternFeature`, which resizes the node's
    /// outputBodyIDs (grow/shrink) and rebuilds every downstream mesh in one
    /// undo step. No-op unless `id` is a pattern.
    func editPatternCount(_ id: FeatureID, _ count: Int) {
        // A multi-direction step is edited in its tool, not inline.
        guard var spec = patternSpec(of: id), spec.directions == nil else { return }
        let clamped = min(max(1, count), patternMaxCount(id))
        guard clamped != spec.count else { return }
        spec.count = clamped
        prepareForHistoryChange()
        session.editPatternFeature(id, spec: spec) { [weak self] in
            self?.session.save()
        }
    }

    /// History-panel edit: change a linear pattern's adjacent-center spacing.
    /// No-op unless `id` is a pattern.
    func editPatternSpacing(_ id: FeatureID, _ v: Double) {
        guard var spec = patternSpec(of: id), spec.directions == nil else { return }
        guard v != spec.spacing else { return }
        spec.spacing = v
        prepareForHistoryChange()
        session.editPatternFeature(id, spec: spec) { [weak self] in
            self?.session.save()
        }
    }

    /// History-panel edit: change a circular pattern's first→last sweep, given
    /// in DEGREES (converted to the radians the spec stores). No-op unless `id`
    /// is a pattern.
    func editPatternAngle(_ id: FeatureID, _ deg: Double) {
        guard var spec = patternSpec(of: id) else { return }
        let radians: Double = deg * Double.pi / 180
        guard radians != spec.totalAngle else { return }
        spec.totalAngle = radians
        prepareForHistoryChange()
        session.editPatternFeature(id, spec: spec) { [weak self] in
            self?.session.save()
        }
    }

    /// Short label for a feature kind (History panel row subtitle).
    static func kindLabel(_ kind: FeatureKind) -> String {
        switch kind {
        case let .primitive(spec, _):
            return spec.displayName
        case let .extrude(_, _, distance, _, boolean, _):
            let verb: String
            switch boolean.op {
            case .subtract: verb = L("Cut", context: "extrude that removes material")
            case .union: verb = L("Extrude +")
            case .intersect: verb = L("Extrude ∩")
            case .newBody: verb = L("Extrude")
            }
            return "\(verb) \(fmt(distance.value)) mm"
        case let .draftExtrude(_, _, distance, taperAngle, _, _):
            return L("Draft \(fmt(distance.value)) mm @ \(fmt(taperAngle.value))°")
        case let .boolean(op, _, _, _):
            return op.rawValue.capitalized
        case let .pushPull(_, distance, _):
            return L("Push/Pull \(fmt(distance.value)) mm")
        case let .moveFace(_, delta):
            return L("Move Face \(fmt(simd_length(delta.point))) mm")
        case let .scaleFace(_, factor):
            return L("Scale Face ×\(fmt(factor.value))")
        case let .rotateFace(_, angle, _):
            return L("Rotate Face \(fmt(angle.value * 180 / .pi))°")
        case let .draftFace(_, _, _, angle):
            return L("Draft Face \(fmt(angle.value))°")
        case let .revolve(_, _, _, angle, _, elevation):
            if let elevation, elevation.value != 0 {
                return L("Revolve \(fmt(angle.value))°, \(fmt(elevation.value)) mm")
            }
            return L("Revolve \(fmt(angle.value))°")
        case .sweep: return L("Sweep")
        case .loft: return L("Loft")
        case .transform: return L("Move")
        case let .translate(design):
            return design.copy ? L("Translate Copy") : L("Translate")
        case .rotateAroundAxis:
            return L("Rotate Around Axis")
        case .scale: return L("Scale")
        case .mirror: return L("Mirror")
        case let .pattern(_, spec, _, _): return L("Pattern ×\(spec.instanceCount)")
        case let .chamfer(_, edges, setback):
            return LCount(edges.count, one: "Chamfer \(fmt(setback.value)) mm (\(edges.count) edge)", other: "Chamfer \(fmt(setback.value)) mm (\(edges.count) edges)")
        case let .fillet(_, edges, radius):
            return LCount(edges.count, one: "Fillet \(fmt(radius.value)) mm (\(edges.count) edge)", other: "Fillet \(fmt(radius.value)) mm (\(edges.count) edges)")
        case let .shell(_, openFaces, thickness, _):
            return openFaces.isEmpty
                ? L("Shell \(fmt(thickness.value)) mm (hollow)")
                : LCount(openFaces.count, one: "Shell \(fmt(thickness.value)) mm (\(openFaces.count) face open)", other: "Shell \(fmt(thickness.value)) mm (\(openFaces.count) faces open)")
        case let .deleteFace(_, faces):
            return LCount(faces.count, one: "Delete Face (\(faces.count) face)", other: "Delete Face (\(faces.count) faces)")
        case let .offsetFace(_, faces, distance):
            return faces.count == 1 ? L("Offset Face \(fmt(distance.value)) mm")
                : L("Offset Face \(fmt(distance.value)) mm (\(faces.count) faces)")
        case let .blendRadius(_, _, radius):
            return L("Offset Face R\(fmt(radius.value)) mm")
        case let .replaceFace(_, _, _, flip):
            return flip ? L("Replace Face (flipped)") : L("Replace Face")
        case let .imprint(_, sketches):
            return sketches.count == 1 ? L("Imprint Edge") : L("Imprint Edge (\(sketches.count) sketches)")
        case let .deleteBody(bodies):
            return LCount(bodies.count, one: "Delete Body", other: "Delete \(bodies.count) Bodies")
        }
    }

    static func fmt(_ v: Double) -> String {
        String(format: "%g", (v * 1000).rounded() / 1000)
    }

    static func errorText(_ error: FeatureError) -> String {
        switch error {
        case let .brokenRef(message): return L("Broken reference: \(message)")
        case .emptyGeometry: return L("Empty geometry")
        case let .kernelFailure(message): return Localization.sentenceCase(message)
        }
    }
}
