//
//  EditorViewModel.swift
//  modlr3d
//
//  The mode state machine bridging SwiftUI chrome, the geometry kernel, and
//  the Metal viewport. All mutations funnel through here; the viewport only
//  reports events.
//

import Foundation
import SwiftData
import Observation
import os
import simd
import Euclid
import ImageIO

enum ViewportEvent {
    case tap(ray: Ray)
    case doubleTap(ray: Ray)
}

/// Camera operations the view model can request from the viewport.
@MainActor
extension ViewportCameraControl {
    func orientationCubeAxisLabels() -> [OrientationCube.FaceLabel] { [] }
    func rotateView(yawDegrees: Double, pitchDegrees: Double) {}
    func animateToNearestOrthoView() {}
    func setFieldOfView(degrees: Double) {}
    var currentGridSpacing: Double { 1 }
    func moveCameraHeadOn(to plane: SketchPlane, fromFront: Bool) { moveCameraHeadOn(to: plane) }
    var cameraEyePosition: SIMD3<Double>? { nil }
    var cameraSide: SIMD3<Double>? { nil }
    var currentStandardView: StandardView? { nil }
    func spinView(degrees: Double) {}
    func orbit(deltaPixels: CGSize) {}
}

protocol ViewportCameraControl: AnyObject {
    func fitScene()
    /// Animate to look head-on at a sketch plane.
    func moveCameraHeadOn(to plane: SketchPlane)
    /// Head-on from the plane's +normal side, whichever side the camera is
    /// on now (2D Section View looks at the cut from the removed side).
    func moveCameraHeadOn(to plane: SketchPlane, fromFront: Bool)
    /// Animate to a standard view (Views popover, spec §7.3).
    func animateToStandardView(_ view: StandardView)
    /// View ▸ Rotate View: turn the camera by these angles (degrees).
    func rotateView(yawDegrees: Double, pitchDegrees: Double)
    /// View ▸ Nearest Ortho View.
    func animateToNearestOrthoView()
    /// View ▸ Field of View: perspective field of view in degrees; 0 is
    /// orthographic.
    func setFieldOfView(degrees: Double)
    /// The grid's minor spacing at the current zoom (Lock Grid Size).
    var currentGridSpacing: Double { get }
    /// Animate to frame a world-space AABB (Items Manager "Zoom to").
    func fitTo(bounds: (min: SIMD3<Float>, max: SIMD3<Float>))
    /// World units per screen point at the camera target depth — converts
    /// screen-space pick tolerances into sketch-plane distances.
    var worldUnitsPerPoint: Double { get }
    /// Project a world-space point to viewport screen points (top-left origin),
    /// or nil when it is behind the camera. Used to place SwiftUI overlays such
    /// as dimension labels (plan §C2).
    func worldToScreenPoint(_ world: SIMD3<Double>) -> CGPoint?
    /// Degrees between the camera eye-line and a plane's normal, 0 = head-on,
    /// 90 = edge-on. Entering a sketch reads this to decide whether the current
    /// view is usable to draw in.
    func offAxisDegrees(to plane: SketchPlane) -> Double
    /// Standard-view names for the orientation-cube faces currently turned
    /// toward the camera, in screen points (spec §7.2).
    func orientationCubeLabels() -> [OrientationCube.FaceLabel]
    /// The cube tripod's X / Y / Z letters, in screen points.
    func orientationCubeAxisLabels() -> [OrientationCube.FaceLabel]
    /// World-units-per-gizmo-unit at `origin` (constant on-screen gizmo size).
    /// The 2D move/rotate overlay uses it to project gizmo-local part anchors.
    func gizmoWorldScale(at origin: SIMD3<Float>) -> Float
    /// The camera's eye in world space — which side of a plane it is on.
    var cameraEyePosition: SIMD3<Double>? { get }
    /// The direction the view is seen from, target to eye. Panning keeps it.
    var cameraSide: SIMD3<Double>? { get }
    /// The standard view the camera shows now; nil off every one.
    var currentStandardView: StandardView? { get }
    /// Turn the picture about the line of sight (the cube's spin arrows).
    func spinView(degrees: Double)
    /// Orbit by a screen drag, as a one-finger drag on empty canvas does
    /// (a finger on a sketch handle once the Pencil is in use).
    func orbit(deltaPixels: CGSize)
}

@MainActor
@Observable
final class EditorViewModel {
    let session: DocumentSession
    var mode: EditorMode = .idle {
        didSet {
            if hoveredSketchTile != nil, !isPickingSketchPlane { hoveredSketchTile = nil }
            if !quickFaceMeasure.isEmpty, mode != oldValue { quickFaceMeasure = [] }
            if mode.isSketching != oldValue.isSketching || mode.sketchID != oldValue.sketchID {
                sketchViewChanged()
            }
            // A sketch Mirror's line pick belongs to the sketch it started in.
            if mode.sketchID != oldValue.sketchID { pendingSketchMirrorIDs = [] }
            // A construction plane selection lives across mixed-pick modes.
            if !mode.holdsMixedPick { selectedPlaneID = nil }
            if mode != .idle { modelSketchMoveToolArmed = false }
            if selectionRailHold != nil, armedSelectionTool == nil { selectionRailHold = nil }
            if mode.primitiveBodyID != oldValue.primitiveBodyID { primitiveEditChanged(from: oldValue) }
            // Picked edges and faces live only while nothing else owns the taps.
            if !mixedPickWriting, !mixedPick.isEmpty, !mode.holdsMixedPick { mixedPick = MixedPick() }
            // Leaving Union / Subtract / Intersect, however it happens, drops its state.
            if case .pickingBooleanTool = oldValue, mode.booleanToolKind == nil { booleanToolLeft() }
            // Leaving Mirror, however it happens, drops its armed state and preview.
            if (oldValue == .pickingMirrorSource || oldValue == .pickingMirrorPlane),
               mode != .pickingMirrorSource && mode != .pickingMirrorPlane,
               armedMirrorTool != nil {
                armedMirrorTool = nil
                mirrorPreviewGeneration &+= 1
                mirrorPreviewEntries.removeAll()
                mirrorTargets = []
                mirrorSketchTarget = nil
                mirrorPlaneTargetID = nil
            }
            // Leaving Translate, however it happens, drops its state and preview.
            if oldValue == .translating && mode != .translating {
                translateTool = nil
                translateRevealedFace = nil
                translatePreviewIDs.removeAll()
                translateBodyDotsCache.removeAll()
            }
            if case .faceSelected = oldValue, mode != oldValue, faceMoveActive {
                faceMoveActive = false
            }
            // A reopened Move, Mirror or Pattern step lives only in its mode.
            if bodyStepEdit != nil, mode != oldValue { bodyStepEditModeChanged() }
            // On opening too: a reopened step's result shows at once.
            if mode != oldValue, mode == .patterning || oldValue == .patterning { syncLinearPatternResult() }
            syncLockedOriginTileSide()
        }
    }
    /// The WHOLE bodies selected. Edges and faces picked alongside them are
    /// in `mixedPick`.
    var selection: Set<BodyID> = [] {
        didSet {
            selectionChanged(from: oldValue)
            if !oldValue.isEmpty, selection.isEmpty { dropCopyIfNothingCopyable() }
        }
    }
    /// The selection (and its tool menu) a rail tool was started on, while
    /// that tool is armed. See `startSelectionTool`.
    var selectionRailHold: SelectionRailHold?
    /// `selection` in the order it was picked: what stays keeps its place,
    /// what comes in is appended in document order.
    var selectionOrder: [BodyID] = []
    /// Edges and faces picked passively: more than one kind, or on more than
    /// one body (`EditorViewModel+MixedPick`).
    var mixedPick = MixedPick()
    /// Set while the mixed pick itself writes `selection` and `mode`, so
    /// those writes do not clear it.
    @ObservationIgnored
    var mixedPickWriting = false
    /// The pick as it was before the last extending tap: a double-tap
    /// arrives after its first tap and undoes it.
    @ObservationIgnored
    var mixedPickBeforeTap: (bodies: Set<BodyID>, pick: MixedPick)?

    /// Multi-select chip (plan §B13, spec §8.1): while on, viewport taps
    /// toggle whole bodies in and out of `selection` instead of replacing
    /// it, and area selects add instead of replace. Boolean tool picking
    /// has its own always-additive tap flow and is unaffected.
    var selectionAdditive = false
    /// Shift is held for the tap being handled (set by the viewport around
    /// one tap). With Settings ▸ Selection Extension it decides whether the
    /// tap extends the selection.
    @ObservationIgnored
    var tapShiftHeld = false
    /// What made the tap or double-tap being handled (set by the viewport
    /// around one tap): a finger, an Apple Pencil, or a mouse/trackpad.
    @ObservationIgnored
    var tapInput: TapInputKind = .pointer
    /// Compatibility for callers that only ask "was it a finger?".
    var doubleTapFromFinger: Bool {
        get { tapInput == .finger }
        set { tapInput = newValue ? .finger : .pointer }
    }

    weak var cameraControl: (any ViewportCameraControl)?

    /// Bumped by the viewport coordinator whenever the camera moves; SwiftUI
    /// overlays that reproject world points (dimension labels, plan §C2) read
    /// it to re-run their layout as the camera orbits/animates.
    var cameraEpoch = 0
    /// The standard view the camera shows now (nil off-view); read with
    /// `cameraEpoch` so the View panel's tick follows orbits.
    var currentStandardView: StandardView? {
        _ = cameraEpoch
        return cameraControl?.currentStandardView
    }
    /// The viewport is drawing its dark background (the app's appearance):
    /// sketch ink that is near-black on the light canvas turns light.
    var darkCanvas = false

    init(project: Project, modelContext: ModelContext) {
        self.session = DocumentSession(project: project, modelContext: modelContext)
        self.session.onWillUndoOrRedo = { [weak self] in
            self?.cancelActiveDragsForHistoryChange()
        }
        self.session.onDidChange = { [weak self] in self?.booleanDocumentChanged() }
        self.session.isDragActive = { [weak self] in self?.isDraggingDocument ?? false }
        loadAutoConstrainSettings()
        // Data-safety warnings from load (newer-format store opens read-only,
        // or rows this build couldn't read) surface once as the alert.
        errorMessage = session.loadWarning
    }

    // MARK: - Scene for the viewport

    /// Highlighted gizmo part during hover/drag (set by the coordinator).
    var gizmoHighlight: GizmoPart?

    /// The part the gizmo overlay draws lit: the one being dragged or
    /// hovered, else the one whose typed entry is open — a tapped arrow or
    /// ring stayed white while its field waited for a value (iPad,
    /// 2026-09-14).
    var litGizmoPart: GizmoPart? { gizmoHighlight ?? axisEntryPart ?? angleEntryPart }

    /// Set once an Apple Pencil has drawn this session. After that, a FINGER
    /// drag in sketch mode navigates (orbits) instead of drawing — the
    /// split where the Pencil creates and the finger manipulates the view. It
    /// stays false for finger-only users, who keep drawing with a finger.
    var sawApplePencil = false

    /// True while the Move tool is armed on a SELECTED FACE: the move gizmo is
    /// shown and dragging it shears the solid (moves the face). A face selection
    /// on its own shows only the extrude arrow; picking Move flips this on.
    var faceMoveActive = false {
        didSet {
            if oldValue && !faceMoveActive {
                endFaceTranslateCleanup()
            }
        }
    }

    /// True while the Scale tool is armed on a SELECTED FACE: the gizmo is shown
    /// as scale grips and dragging it scales the face about its centre, tapering
    /// the solid. Mutually exclusive with `faceMoveActive`.
    var faceScaleActive = false

    /// True while the Rotate tool is armed on a SELECTED FACE: the gizmo shows its
    /// rotation rings and dragging one rotates the face about that axis through
    /// its centre (an in-plane ring tilts the solid, the normal ring twists it).
    /// Mutually exclusive with `faceMoveActive` / `faceScaleActive`.
    var faceRotateActive = false

    /// The face gizmo is in SCALE mode (grips) rather than move (arrows).
    var gizmoIsScale: Bool { faceScaleActive }

    /// Whether the move gizmo offers its rotation rings. A body/image rotates; a
    /// selected FACE normally only translates/scales, but the Rotate tool arms
    /// the rings so a ring drag rotates the face (tilt/twist the solid).
    var gizmoAllowsRotation: Bool {
        if case .faceSelected = mode { return faceRotateActive }
        return true
    }

    /// User-facing error surfaced as an alert.
    var errorMessage: String?

    /// Surface an unexpected failure (kernel produced nothing, rebuild or
    /// export broke) as an error alert.
    func reportFailure(_ message: String) {
        errorMessage = Localization.sentenceCase(message)
    }

    /// Short, non-blocking explanation shown as a pill — e.g. why a tool is
    /// unavailable for the current selection. An alert would be too heavy for
    /// something the user can simply retry differently. Clears itself.
    var notice: String?
    private var noticeToken = 0
    /// What the last STEP read made of its file — declared solids, stitched
    /// solids, open sheets, dropped shapes — for the agent reply, which has
    /// to say in numbers what the notice says in words.
    var lastSTEPReadSummary: STEPReadSummary?

    func showNotice(_ text: String) {
        notice = Localization.sentenceCase(text)
        noticeToken &+= 1
        let token = noticeToken
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, self.noticeToken == token else { return }
            self.notice = nil
        }
    }

    /// The selection is a curved face, so the planar-only tools (push/pull, and
    /// the Move/Scale/Rotate face transforms) can't act on it.
    var selectionIsCurvedFace: Bool {
        if case .faceSelected = mode { return toolOutline?.curvedRegion == true }
        return false
    }

    /// Set by the viewport coordinator: renders the current scene offscreen.
    var thumbnailProvider: (() -> Data?)?

    /// Set by the viewport coordinator: offscreen render with screenshot
    /// options (width, height, transparent background, show grid).
    var screenshotProvider: ((Int, Int, Bool, Bool) -> Data?)?

    /// All solid bodies, or nil (with a user-facing error) when empty.
    func exportableBodies() -> [Body]? {
        let bodies = session.document.bodies
        guard !bodies.isEmpty else {
            errorMessage = L("Nothing to export — the design has no solid bodies.")
            return nil
        }
        return bodies
    }

    /// STL of the whole document, or nil when empty.
    func exportSTL() -> Data? {
        exportableBodies().map { STLExporter.binarySTL(bodies: $0) }
    }

    /// OBJ of the whole document, or nil when empty. Geometry only: the
    /// Export menu goes through `exportOBJFiles`, which adds the materials.
    func exportOBJ() -> Data? {
        exportableBodies().map { Data(OBJExporter.obj(bodies: $0).utf8) }
    }

    /// Does any body, or any painted face, have a material? An OBJ export
    /// then comes with an MTL.
    var designHasMaterials: Bool {
        session.document.bodies.contains { $0.material != nil || !$0.faceMaterials.isEmpty }
    }

    /// The files an OBJ export writes (#133): the OBJ, or one per body, and
    /// an MTL beside them when a body or a face has a material. Nil (with a
    /// user-facing error) when the design is empty.
    func exportOBJFiles(designName: String, perBody: Bool) -> [(fileName: String, data: Data)]? {
        exportableBodies().map { OBJExporter.files(bodies: $0, designName: designName, perBody: perBody) }
    }

    /// File ▸ Export to Slicer: the VISIBLE bodies as a Z-up 3MF standing
    /// on the bed (`SlicerExport`), or nil with an error when none show.
    func exportForSlicer() -> Data? {
        let bodies = session.document.bodies.filter { !$0.isHidden }
        guard !bodies.isEmpty else {
            errorMessage = session.document.bodies.isEmpty
                ? L("Nothing to export — the design has no solid bodies.")
                : L("Nothing to print — every body is hidden.")
            return nil
        }
        return SlicerExport.threeMF(bodies: bodies)
    }

    // MARK: - Drawings (spec §15)

    /// File ▸ New Drawing: the drawing sheet is up.
    var showDrawingSheet = false
    /// The drawing on the sheet: a working copy of one of the document's
    /// drawings, written back as one undo step ("Edit Drawing") when the
    /// sheet closes or another drawing is opened.
    var activeDrawing: SavedDrawing?
    /// The sheet of the active drawing on screen (0 is the first).
    var activeSheet = 0

    /// The active drawing as its active sheet shows it; edits go back to
    /// that sheet (and the drawing-wide title, standard and title block).
    var shownDrawing: SavedDrawing? {
        get { activeDrawing?.onSheet(activeSheet) }
        set { if let newValue { activeDrawing?.setSheet(activeSheet, from: newValue) } }
    }

    /// The active sheet's options (what the options form edits).
    var drawingOptions: DrawingOptions {
        get { shownDrawing?.options ?? DrawingOptions() }
        set { shownDrawing?.options = newValue }
    }

    /// The active drawing's section views, detail views, chosen bodies and
    /// moved views (what the sheet's controls edit).
    var drawingSections: [DrawingSectionView] {
        get { shownDrawing?.sections ?? [] }
        set { shownDrawing?.sections = newValue }
    }
    var drawingDetails: [DrawingDetailView] {
        get { shownDrawing?.details ?? [] }
        set { shownDrawing?.details = newValue }
    }
    var drawingBodyIDs: [BodyID] {
        get { shownDrawing?.bodyIDs ?? [] }
        set { shownDrawing?.bodyIDs = newValue }
    }
    var drawingViewOffsets: [String: SIMD2<Double>] {
        get { shownDrawing?.viewOffsets ?? [:] }
        set { shownDrawing?.viewOffsets = newValue }
    }

    /// The active drawing's dimensions and notes.
    var drawingAnnotations: [DrawingAnnotation] {
        get { shownDrawing?.annotations ?? [] }
        set { shownDrawing?.annotations = newValue }
    }

    /// The preview's tool, a dimension's first point (view, view
    /// coordinates) or first edge, and the selected annotation.
    var drawingTool: DrawingTool = .move {
        didSet {
            drawingPendingPoint = nil
            drawingPendingSecondPoint = nil
            drawingPendingEdge = nil
        }
    }
    var drawingPendingPoint: (view: String, point: SIMD2<Double>)?
    /// A bolt circle's second point.
    var drawingPendingSecondPoint: (view: String, point: SIMD2<Double>)?
    var drawingPendingEdge: DrawingEdgePick?
    var drawingSelectedAnnotation: UUID?

    /// What the preview's tool does, under the tool picker.
    var drawingToolHint: String {
        switch drawingTool {
        case .move: L("Drag views, dimensions and notes. Tap one to select it.")
        case .dimension:
            if drawingPendingEdge != nil {
                L("Tap another edge for the angle between them, or a corner for the distance to it.")
            } else if drawingPendingPoint != nil {
                L("Tap the second point, or an edge, on the same view.")
            } else {
                L("Tap two corners or two edges of a view — or a circle's outline for its diameter.")
            }
        case .note: L("Tap a line to point at it, or anywhere on the sheet for a free note.")
        case .centerline:
            if drawingPendingEdge != nil {
                L("Tap the edge parallel to it.")
            } else if drawingPendingPoint != nil {
                L("Tap the second point or circle on the same view.")
            } else {
                L("Tap two parallel edges for the centreline between them, or two points or circles for the line through them.")
            }
        case .boltCircle:
            if drawingPendingSecondPoint != nil {
                L("Tap the third hole or point.")
            } else if drawingPendingPoint != nil {
                L("Tap the second hole or point on the same view.")
            } else {
                L("Tap three holes or points of a view for the circle through their centres.")
            }
        }
    }

    /// The points picked so far for a dimension, centreline or bolt circle, on the sheet.
    var drawingPendingSheetPoints: [SIMD2<Double>] {
        let layout = drawingLayout()
        return [drawingPendingPoint, drawingPendingSecondPoint].compactMap { pending in
            pending.flatMap { p in layout.viewTransforms[p.view].map { $0.sheet(p.point) } }
        }
    }

    /// The first edge of a dimension being placed, on the sheet.
    var drawingPendingSheetEdge: (a: SIMD2<Double>, b: SIMD2<Double>)? {
        guard let edge = drawingPendingEdge,
              let transform = drawingLayout().viewTransforms[edge.view] else { return nil }
        return (transform.sheet(edge.a), transform.sheet(edge.b))
    }

    @ObservationIgnored
    var drawingAnnotationGrab: (id: UUID, offset: SIMD2<Double>)?

    @ObservationIgnored
    var lastDrawingID: UUID?

    struct DrawingCacheKey: Equatable {
        let drawing: SavedDrawing
        let sheet: Int
        let revision: Int
        let unit: String
    }
    struct DrawingProjectionKey: Equatable {
        let revision: Int
        let bodyIDs: [BodyID]
    }
    @ObservationIgnored
    var drawingCache: (key: DrawingCacheKey, layout: DrawingLayout)?
    @ObservationIgnored
    let drawingViews = DrawingViewCache()
    @ObservationIgnored
    var drawingProjectionKey: DrawingProjectionKey?

    /// The pull-arrow handle, computed WITHOUT assembling the full scene.
    /// `ExtrudeGizmoOverlay` re-reads it on every camera move (`cameraEpoch`)
    /// and the viewport per drag tick — reading it off `scene` made plain
    /// orbiting rebuild every drawable each frame (2026-08-25 review, S2).
    /// Priority mirrors the scene builder's old last-write-wins order: an
    /// armed profile tool wins; the section arrow appears only with no tool
    /// armed; the blend-edge arrow comes last.
    var pullArrowState: PullArrowState? {
        // Visualization is not for editing: no handles.
        if visualizeActive { return nil }
        // Picking the revolve axis: only the pick, not Extrude's arrow.
        if case .pickingRevolveAxis = mode { return nil }
        // Offset Plane with its reference picked: its own arrow, ahead of
        // the Section View arrow (a section can be up with no tool armed).
        if let arrow = planeOffsetArrowState { return arrow }
        // Armed profile tool (extrude / revolve). Suppressed
        // while a face Move/Scale/Rotate tool is armed: then only that gizmo
        // shows, and drags reach it (shear/taper) instead of the arrow.
        if let context = toolContext, !context.curvedRegion || context.isOffsetFace,
           !faceMoveActive, !faceScaleActive, !faceRotateActive {
            let centroid = context.plane.toWorld(context.profile.centroid)
            switch context.kind {
            case .extrude(let distance):
                // Profiles of several sketches: nothing to pull, only Loft.
                if context.spansSketches { return nil }
                let n = context.plane.normal
                let tip = centroid + n * distance
                return PullArrowState(
                    origin: SIMD3(Float(tip.x), Float(tip.y), Float(tip.z)),
                    direction: SIMD3(Float(n.x), Float(n.y), Float(n.z)),
                    isValid: context.isPendingValid,
                    base: SIMD3(Float(centroid.x), Float(centroid.y), Float(centroid.z))
                )
            case .revolve:
                return nil // the ring handle (`revolveHandleState`)
            case .sweep, .loft:
                break // no drag-editable parameter → no arrow
            }
        }
        // Section plane drag (offset-plane pattern); defers to a profile tool.
        if let section = sectionState, toolContext == nil {
            let plane = section.plane
            let n = simd_normalize(section.basePlane.normal)
            return PullArrowState(
                origin: SIMD3(Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z)),
                direction: SIMD3(Float(n.x), Float(n.y), Float(n.z))
            )
        }
        // Drag-to-size handle (spec §4.3 edge arrows): on the LAST picked
        // blend edge's inward bisector, pointing INTO the body — dragging
        // the way it points carves a bigger blend. At size 0 it touches the
        // edge; it then travels along the bisector by the drag's own
        // distance (in for a chamfer or a fillet from Tools, out for an open
        // pick's fillet), so it stays under the finger and the dotted line
        // from the edge grows behind it.
        if case .pickingBlendEdges(let blendKind) = mode, let bodyID = blendBodyID,
           let body = session.document.body(with: bodyID),
           let last = blendSelectedEdges.last {
            var bis = last.normalA + last.normalB
            let bl = simd_length(bis)
            if bl > 1e-5 {
                bis /= bl
                let matrix = body.transform.matrixFloat
                let mid4 = matrix * SIMD4(last.midpoint, 1)
                let dir4 = matrix * SIMD4(-bis, 0)   // inward, world space
                let dir = simd_normalize(SIMD3(dir4.x, dir4.y, dir4.z))
                let edge = SIMD3(mid4.x, mid4.y, mid4.z)
                // World mm along the arrow, the drag's own measure (body
                // scale folded in, as the drag's delta is in world mm).
                let size = Float(blendKindOpen && blendKind == .fillet ? -blendValue : blendValue)
                return PullArrowState(
                    origin: edge + dir * size,
                    direction: dir,
                    isValid: !blendDragPastLimit
                        && ((approximateBlendPreview != nil && blendPreviewFailure == nil)
                            || blendPreview != nil || blendValue <= 1e-6),
                    base: edge,
                    handleSide: 0
                )
            }
        }
        if let shell = shellArrowState { return shell }
        return nil
    }

    /// Shell's drag arrow: on the LAST picked open face's boundary (from the
    /// source body), or on the closed body's top surface when no face is open,
    /// pointing inward with the handle travelling the signed thickness along
    /// it. World mm like the blend arrow.
    var shellArrowState: PullArrowState? {
        guard case .pickingShellFaces = mode, let body = shellSourceBody else { return nil }
        let matrix = body.transform.matrixFloat
        let up4 = matrix.inverse * SIMD4<Float>(0, 1, 0, 0)
        let up = SIMD3(Double(up4.x), Double(up4.y), Double(up4.z))
        guard let anchor = shellArrowAnchor(for: body, up: up) else { return nil }
        let p = SIMD3<Float>(Float(anchor.point.x), Float(anchor.point.y), Float(anchor.point.z))
        let i = SIMD3<Float>(Float(anchor.inward.x), Float(anchor.inward.y), Float(anchor.inward.z))
        let base4 = matrix * SIMD4(p, 1)
        let dir4 = matrix * SIMD4(i, 0)
        let dirLength = simd_length(SIMD3(dir4.x, dir4.y, dir4.z))
        guard dirLength > 1e-9 else { return nil }
        let dir = SIMD3(dir4.x, dir4.y, dir4.z) / dirLength
        let base = SIMD3(base4.x, base4.y, base4.z)
        return PullArrowState(
            // The thickness is body-local: `scale` as far in the world.
            origin: base + dir * Float(shellThickness * body.transform.scale),
            direction: dir,
            // Red while held at the last size that built, past the refused
            // limit, or refused; the mesh showing means this size is not known
            // to fail.
            isValid: !shellDragPastLimit && (approximateShellPreview != nil
                || (!shellPreviewHeld && !shellCurrentInputRefused)),
            base: base,
            handleSide: 0)
    }

    var scene: ViewportScene {
        _ = session.changeCount // establish observation dependency
        var drawables: [BodyDrawable] = []
        // During a face push/pull, the preview IS the modified source body, so
        // hide the original to avoid it poking through the preview.
        // A face pull that GROWS the body: the body stays as it is and the
        // result is the ghost, so the added material shows faint around it
        // (the old body would sit inside the new one, and a ghost of it
        // would never show).
        let facePullGrows: Bool = {
            guard let context = toolContext, context.previewReplacesSource,
                  context.preview != nil,
                  case .extrude(let distance) = context.kind else { return false }
            // A round re-made bigger cuts deeper into a convex corner (and
            // fills more of a concave one).
            if context.reblendsFace {
                if case .cylinder(_, let convex) = context.offsetTargets[0].surface, !convex {
                    return distance > 0
                }
                return distance < 0
            }
            return distance > 0
        }()
        let approxSource: (approx: (mesh: RenderMesh, distance: Double, isAdditive: Bool, revision: UInt64, edges: FeatureEdgeSet?), source: Body)? = {
            guard let approx = approximateFacePreview,
                  let context = toolContext, case .extrude = context.kind,
                  let source = faceToolSource(context) else { return nil }
            return (approx, source)
        }()
        // A face drag that grows the body (push/pull, Offset Face or the
        // face's own prism) draws its mesh result as the ghost over the
        // untouched source, so the added material shows faint (the exact
        // preview draws its result that way); a drag that removes material
        // shows the result solid in the source's place, with the old body as
        // the ghost.
        let slabIsGhost = approxSource?.approx.isAdditive ?? false
        // A result built for the other sign (the drag crossed zero) is not
        // shown: the source stays unchanged until the matching one lands.
        let approxFaceResultShown = approximateFaceResult.flatMap { result in
            approxSource.map { $0.approx.isAdditive == result.isAdditive } == true ? result : nil
        }
        let facePreviewSource: BodyID? = {
            // An approximate drag keeps its source body until its mesh result
            // lands, then the result stands in for it (unless it is the ghost).
            if let approxSource {
                return approxFaceResultShown != nil && !slabIsGhost ? approxSource.source.id : nil
            }
            return (toolContext?.previewReplacesSource == true && toolContext?.preview != nil
                    && !facePullGrows)
                ? toolContext?.sourceBody : nil
        }()
        let approxBlendSource: (approx: (mesh: RenderMesh, kind: BlendKind, value: Double, isAdditive: Bool, revision: UInt64, edges: FeatureEdgeSet?), source: Body)? = {
            guard let approx = approximateBlendPreview,
                  case .pickingBlendEdges = mode,
                  let source = blendSource else { return nil }
            return (approx, source)
        }()
        // A new chamfer/fillet on concave edges only adds material: like a
        // growing face drag, the body stays and the result is the ghost.
        let blendGrows = blendEditingFeature == nil && !blendSelectedEdges.isEmpty
            && blendSelectedEdges.allSatisfy { !$0.isConvex }
        // A live chamfer/fillet preview also replaces its source body (or ghosts
        // it during a subtractive approximate drag).
        let blendPreviewSource: BodyID? = {
            if blendGrows { return nil }
            if approxBlendSource != nil {
                // Editing an existing feature swaps the (already blended)
                // document body for the unblended source until the mesh
                // result lands; the result then stands in for the body.
                return blendEditingFeature != nil || approximateBlendResult != nil ? blendBodyID : nil
            }
            return blendPreview != nil ? blendBodyID : nil
        }()
        // …and so does a live shell preview.
        // The mesh approximation, or an edit's unshelled input at zero,
        // stands in the same way.
        let shellStandsIn = shellPreview != nil || approximateShellPreview != nil
            || (shellEditSource != nil && { if case .pickingShellFaces = mode { return true }; return false }())
        let shellPreviewSource: BodyID? = shellStandsIn ? shellBodyID : nil
        let shellHiddenEdgesID = shellHiddenEdgesBodyID
        // …and a live delete-face heal.
        let deleteFacePreviewSource: BodyID? =
            deleteFacePreview != nil ? deleteFaceBodyID : nil
        // …and a live replace-face result.
        let replaceFacePreviewSource: BodyID? =
            replaceFacePreview != nil ? replaceFaceBodyID : nil
        // …and the armed boolean draws its picks itself.
        let booleanHidden = booleanHiddenBodyIDs
            .union(linearPatternHiddenBodyIDs)
            .union(circularPatternHiddenBodyIDs)
            .union(pathPatternHiddenBodyIDs)

        // A preview that replaces its source body IS that body mid-edit, so it
        // wears the source's material — without this, a blue part turned the
        // default grey for the whole push/pull, blend, shell or face edit.
        func sourceMaterial(_ sourceID: BodyID?, on preview: Body) -> BodyMaterial? {
            guard let sourceID, let spec = session.document.body(with: sourceID)?.material else { return nil }
            return BodyMaterial(spec: spec, meshHasTexcoords: preview.render.texcoords != nil)
        }

        // The body an approximate drag edits wears its own look, never the
        // selection tint, so the preview reads as the result.
        let approxNeutralBodyID: BodyID? = approxSource?.source.id
            ?? (blendEditingFeature == nil ? approxBlendSource?.source.id : nil)
        // Pattern – Linear / Circular / Along Path lights the bodies it copies, not the selection.
        let highlighted: Set<BodyID> = isLinearPatternOpen
            ? Set(linearPattern?.sources ?? [])
            : isCircularPatternOpen ? Set(circularPattern?.sources ?? [])
            : isPathPatternOpen ? Set(pathPattern?.sources ?? [])
            : isRotateAroundAxisOpen ? rotateAroundAxisBodyIDs
            : selection
        var patches: [FacePatchDrawable] = []
        // Isolate (spec §16.2): a transient override hides everything outside
        // the isolated set without touching persisted visibility.
        for body in sceneBodies
        where !body.isHidden
            && body.id != facePreviewSource
            && body.id != blendPreviewSource
            && body.id != shellPreviewSource
            && body.id != deleteFacePreviewSource
            && body.id != replaceFacePreviewSource
            && !booleanHidden.contains(body.id)
            && (isolatedBodyIDs?.contains(body.id) ?? true) {
            var selectionState = SelectionStateNone.rawValue
            if highlighted.contains(body.id), body.id != approxNeutralBodyID {
                selectionState = SelectionStateSelected.rawValue
            }
            // A face selection highlights just the face (bright blue overlay
            // below), not the whole body — the body stays neutral.
            if case .faceSelected(let faceBodyID) = mode, faceBodyID == body.id {
                selectionState = SelectionStateNone.rawValue
            }
            // Loft highlights its picked sections, not the body one came from.
            if mode == .pickingLoftProfiles { selectionState = SelectionStateNone.rawValue }
            // Faces with their own material are drawn by their patches, so
            // the body leaves them out (a glass face is then see-through).
            var drawable = BodyDrawable(
                id: body.id,
                renderMesh: body.render,
                edges: body.edges,
                meshRevision: body.meshRevision,
                modelMatrix: body.transform.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: selectionState,
                material: body.material.map {
                    BodyMaterial(spec: $0, meshHasTexcoords: body.render.texcoords != nil)
                }
            )
            if let drawn = faceMaterialDrawnIndices(body) {
                drawable.drawnIndices = drawn.indices
                drawable.drawnRevision = drawn.revision
            }
            // The body Shell is hollowing shows its hidden edges.
            drawable.showsHiddenEdges = body.id == shellHiddenEdgesID
            // Pattern – Linear / Circular / Along Path originals stay visible through overlapping copies.
            drawable.showsThrough = Self.linearPatternShowsThrough(
                body.id, isOpen: isLinearPatternOpen, sources: linearPattern?.sources)
                || Self.linearPatternShowsThrough(
                    body.id, isOpen: isCircularPatternOpen, sources: circularPattern?.sources)
                || Self.linearPatternShowsThrough(
                    body.id, isOpen: isPathPatternOpen, sources: pathPattern?.sources)
            if let preview = deviationPreview, preview.reference == body.id,
               preview.meshRevision == body.meshRevision, preview.texcoords.count == body.render.positions.count {
                // The reference wears the deviation colours: its own mesh
                // with texcoords into the ramp, drawn through the textured
                // pipeline like an imported photo; its own material and
                // selection tint step aside so the colours mean one thing.
                var mesh = body.render
                mesh.texcoords = preview.texcoords
                drawable.renderMesh = mesh
                drawable.meshRevision = body.meshRevision &+ preview.stamp
                drawable.drawnIndices = nil
                drawable.drawnRevision = nil
                drawable.selectionState = SelectionStateNone.rawValue
                drawable.material = BodyMaterial(baseColor: SIMD4(1, 1, 1, 1), metallic: 0, roughness: 0.9,
                                                 textureData: preview.ramp, textureRevision: preview.stamp)
            } else if let preview = deviationPreview, preview.model == body.id {
                // The model, ghosted behind the colours.
                var material = drawable.material ?? BodyMaterial(baseColor: drawable.baseColor)
                material.baseColor.w = 0.28
                material.textureData = nil
                material.textureRevision = 0
                drawable.material = material
                drawable.selectionState = SelectionStateNone.rawValue
            }
            drawables.append(drawable)
            patches += facePatches(body, selectionState: selectionState)
        }
        var scene = ViewportScene(bodies: drawables)
        scene.facePatches = patches
        scene.decals = decalDrawables(drawn: Set(drawables.map(\.id)))
        scene.gridPlane = activeSketch?.plane ?? hoveredSketchTile ?? workPlane
            ?? (gridPosition == .xy ? nil : gridPosition.plane)
        scene.lockedGridSpacing = lockedGridSpacing
        scene.gridImperial = AppSettings.shared.unit.isImperial
        scene.surfaceAnalysis = surfaceAnalysis
        appendBooleanToolDrawables(to: &scene)

        // Tool preview (extrude/revolve): translucent accent body — except a
        // face push/pull preview replaces the source body, so it renders as a
        // solid selected body (the real edited result), with the old shape as
        // the ghost — unless the drag grows the body: then the body stays and
        // the result is the ghost, so the added material shows faint.
        // Revolve draws its own (mesh, then exact) preview.
        if toolContext?.angle != nil {
            if let drawable = revolvePreviewDrawable { scene.bodies.append(drawable) }
        } else if toolContext?.sweepDesign != nil {
            // Sweep too.
            if let drawable = sweepPreviewDrawable { scene.bodies.append(drawable) }
        } else if toolContext?.loftDesign != nil {
            // And Loft.
            if let drawable = loftPreviewDrawable { scene.bodies.append(drawable) }
        } else if let (_, source) = approxSource {
            // Until the first mesh result lands the source shows unchanged.
            if let result = approxFaceResultShown {
                // Bit 60 is reserved for approximate drag previews (distinct from
                // blends 62, shell 61, delete-face 57, and replace-face 56).
                scene.bodies.append(BodyDrawable(
                    id: approxFacePreviewID,
                    renderMesh: result.mesh,
                    edges: result.edges,
                    meshRevision: (1 << 60) | result.revision,
                    modelMatrix: source.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStateNone.rawValue,
                    isTranslucent: slabIsGhost,
                    isGhost: slabIsGhost,
                    material: slabIsGhost ? nil : sourceMaterial(source.id, on: source)
                ))
                if !slabIsGhost {
                    scene.bodies.append(BodyDrawable(
                        id: facePullGhostID,
                        renderMesh: source.render,
                        edges: source.edges,
                        meshRevision: source.meshRevision,
                        modelMatrix: source.transform.matrixFloat,
                        baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                        selectionState: SelectionStateNone.rawValue,
                        isTranslucent: true,
                        isGhost: true
                    ))
                }
            }
        } else if let preview = toolContext?.preview, facePullGrows {
            scene.bodies.append(BodyDrawable(
                id: preview.id,
                renderMesh: preview.render,
                edges: preview.edges,
                meshRevision: preview.meshRevision,
                modelMatrix: preview.transform.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: SelectionStateNone.rawValue,
                isTranslucent: true,
                isGhost: true
            ))
        } else if let preview = toolContext?.preview {
            let replacesSource = facePreviewSource != nil
            scene.bodies.append(BodyDrawable(
                id: preview.id,
                renderMesh: preview.render,
                edges: preview.edges,
                meshRevision: preview.meshRevision,
                modelMatrix: preview.transform.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                // The face push/pull result renders as a neutral body (like the
                // committed result), not an orange "selected" body.
                selectionState: replacesSource
                    ? SelectionStateNone.rawValue : SelectionStatePreview.rawValue,
                isTranslucent: !replacesSource,
                // A fresh sketch extrude's accent ghost stays uncoloured.
                material: replacesSource ? sourceMaterial(facePreviewSource, on: preview) : nil
            ))
            // The body as it was before the push/pull, faded, to compare
            // against — the same ghost a fillet or chamfer preview leaves.
            if facePreviewSource != nil, let before = toolContext.flatMap(faceToolSource) {
                scene.bodies.append(BodyDrawable(
                    id: facePullGhostID,
                    renderMesh: before.render,
                    edges: before.edges,
                    meshRevision: before.meshRevision,
                    modelMatrix: before.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStateNone.rawValue,
                    isTranslucent: true,
                    isGhost: true
                ))
            }
        }

        // Live shell preview: the hollowed source body rendered neutrally in
        // place of the original (spec §4.4 live feedback). The cheap mesh
        // approximation, when up, is drawn exactly the same way; editing
        // with nothing built yet shows the unshelled input.
        if shellPreviewSource != nil, let source = shellSourceBody {
            var drawable: BodyDrawable?
            if let approx = approximateShellPreview {
                // Bit 55 is reserved for the approximate shell (distinct from
                // blends 62, shell 61, approximate face 60, approximate blend
                // 59, edit sources 58, delete-face 57, replace-face 56).
                drawable = BodyDrawable(
                    id: source.id,
                    renderMesh: approx.mesh,
                    edges: approx.edges,
                    meshRevision: (1 << 55) | approx.revision,
                    modelMatrix: source.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStateNone.rawValue,
                    material: shellBodyID.flatMap { session.document.body(with: $0)?.material }
                        .map { BodyMaterial(spec: $0, meshHasTexcoords: false) })
            } else if let preview = shellPreview {
                drawable = BodyDrawable(
                    id: preview.id,
                    renderMesh: preview.render,
                    edges: preview.edges,
                    meshRevision: preview.meshRevision,
                    modelMatrix: preview.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStateNone.rawValue,
                    material: sourceMaterial(shellBodyID, on: preview))
            } else if shellEditSource != nil {
                // Bit 54: the edit's input, distinct from the document's
                // (hollow) copy of the same body in GPUResourceCache.
                drawable = BodyDrawable(
                    id: source.id,
                    renderMesh: source.render,
                    edges: source.edges,
                    meshRevision: (1 << 54) | source.meshRevision,
                    modelMatrix: source.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStateNone.rawValue,
                    material: sourceMaterial(shellBodyID, on: source))
            }
            if var drawable {
                drawable.showsHiddenEdges = source.id == shellHiddenEdgesID
                scene.bodies.append(drawable)
            }
        }

        // Live delete-face preview: the healed body in place of the original.
        if let preview = deleteFacePreview {
            scene.bodies.append(BodyDrawable(
                id: preview.id,
                renderMesh: preview.render,
                edges: preview.edges,
                meshRevision: preview.meshRevision,
                modelMatrix: preview.transform.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: SelectionStateNone.rawValue,
                material: sourceMaterial(deleteFaceBodyID, on: preview)
            ))
        }

        // Live replace-face preview: the extended/trimmed body in place of the
        // original.
        if let preview = replaceFacePreview {
            scene.bodies.append(BodyDrawable(
                id: preview.id,
                renderMesh: preview.render,
                edges: preview.edges,
                meshRevision: preview.meshRevision,
                modelMatrix: preview.transform.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: SelectionStateNone.rawValue,
                material: sourceMaterial(replaceFaceBodyID, on: preview)
            ))
        }

        // Replace Face picks: the face being MOVED in blue, drawn from the
        // original mesh (the preview has already moved it). The target face is
        // not filled — it is not being changed, and colouring it the same way
        // would suggest it is.
        if case .pickingReplaceFace = mode, let bodyID = replaceFaceBodyID,
           let body = session.document.body(with: bodyID),
           let face = replaceSourceFace {
            let matrix = body.transform.matrixFloat
            var triangles: [SIMD3<Float>] = []
            for t in face.triangles where t < body.render.triangleCount {
                for k in 0..<3 {
                    let index = Int(body.render.indices[t * 3 + k])
                    let world = matrix * SIMD4(body.render.positions[index], 1)
                    triangles.append(SIMD3(world.x, world.y, world.z))
                }
            }
            if !triangles.isEmpty {
                scene.profileFills.append(SketchFillBatch(
                    triangles: triangles,
                    color: SIMD4(0.16, 0.55, 1.0, 0.72)
                ))
            }
        }

        // Picked faces (Delete Face): red fills over what Apply will remove,
        // drawn from the ORIGINAL mesh — the preview has already healed them
        // away, so this is the only thing showing what is selected. Red, not
        // the shell pick's blue: this one destroys geometry.
        if case .pickingDeleteFaces = mode, let bodyID = deleteFaceBodyID,
           let body = session.document.body(with: bodyID) {
            let matrix = body.transform.matrixFloat
            var triangles: [SIMD3<Float>] = []
            for target in deleteFaceTargets {
                for t in target.triangles where t < body.render.triangleCount {
                    for k in 0..<3 {
                        let index = Int(body.render.indices[t * 3 + k])
                        let world = matrix * SIMD4(body.render.positions[index], 1)
                        triangles.append(SIMD3(world.x, world.y, world.z))
                    }
                }
            }
            if !triangles.isEmpty {
                scene.profileFills.append(SketchFillBatch(
                    triangles: triangles,
                    color: SIMD4(0.95, 0.26, 0.21, 0.65)
                ))
            }
        }

        // Picked open faces (Shell): vivid-blue fills over the faces the shell
        // will cut open, drawn from the ORIGINAL body's mesh so the user sees
        // the selection even after the preview removes those faces. The
        // triangles were picked from the SOURCE body (the replayed input while
        // editing — the document's copy is already hollow). Hidden while the
        // arrow is dragged so the wall can be read.
        if case .pickingShellFaces = mode, !shellDragActive, let body = shellSourceBody {
            let triangles = Self.worldTriangles(of: body, triangles: shellSelectedFaces.flatMap(\.triangles))
            if !triangles.isEmpty {
                scene.profileFills.append(SketchFillBatch(
                    triangles: triangles,
                    color: SIMD4(0.16, 0.55, 1.0, 0.72)
                ))
            }
        }

        // Live chamfer/fillet preview: either the approximate drag strip over a
        // ghosted source body, or the exact blended source body rendered
        // neutrally in place of the original (spec §4.3 live feedback).
        if let (_, source) = approxBlendSource {
            if let result = approximateBlendResult {
                // Bit 59 is reserved for approximate blend results (distinct from
                // blends 62, shell 61, approximate face 60, delete-face 57, and replace-face 56).
                scene.bodies.append(BodyDrawable(
                    id: approxBlendPreviewID,
                    renderMesh: result.mesh,
                    edges: result.edges,
                    meshRevision: (1 << 59) | result.revision,
                    modelMatrix: source.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStateNone.rawValue,
                    isTranslucent: blendGrows,
                    isGhost: blendGrows,
                    material: blendGrows ? nil : sourceMaterial(blendBodyID, on: source)
                ))
                if !blendGrows, let bodyID = blendBodyID, let before = session.document.body(with: bodyID) {
                    scene.bodies.append(BodyDrawable(
                        id: blendGhostID,
                        renderMesh: before.render,
                        edges: before.edges,
                        meshRevision: before.meshRevision,
                        modelMatrix: before.transform.matrixFloat,
                        baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                        selectionState: SelectionStateNone.rawValue,
                        isTranslucent: true,
                        isGhost: true
                    ))
                }
            } else if blendEditingFeature != nil {
                // The document body is already blended; stand the unblended
                // source in for it until the result lands.
                scene.bodies.append(BodyDrawable(
                    id: source.id,
                    renderMesh: source.render,
                    edges: source.edges,
                    // Bit 58 keeps the unblended edit source distinct from the
                    // live document body's low revision in GPUResourceCache.
                    meshRevision: (1 << 58) | source.meshRevision,
                    modelMatrix: source.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStateNone.rawValue,
                    material: sourceMaterial(blendBodyID, on: source)
                ))
            }
        } else if let preview = blendPreview {
            scene.bodies.append(BodyDrawable(
                id: preview.id,
                renderMesh: preview.render,
                edges: preview.edges,
                meshRevision: preview.meshRevision,
                modelMatrix: preview.transform.matrixFloat,
                baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                selectionState: SelectionStateNone.rawValue,
                isTranslucent: blendGrows,
                isGhost: blendGrows,
                material: blendGrows ? nil : sourceMaterial(blendBodyID, on: preview)
            ))
            // The shape as it was before this edit, faded, to compare
            // against; gone once the blend is applied or cancelled.
            // Translucent bodies are never picked.
            if !blendGrows, let bodyID = blendBodyID, let before = session.document.body(with: bodyID) {
                scene.bodies.append(BodyDrawable(
                    id: blendGhostID,
                    renderMesh: before.render,
                    edges: before.edges,
                    meshRevision: before.meshRevision,
                    modelMatrix: before.transform.matrixFloat,
                    baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                    selectionState: SelectionStateNone.rawValue,
                    isTranslucent: true,
                    isGhost: true
                ))
            }
        }

        // Selected-face highlight: the picked face where it IS in the document
        // body, never moved with a preview. It stays as a reference, so where
        // material is removed it shows in front of the result, and where
        // material is added it sits inside the result, hidden by depth.
        if case .faceSelected(let bodyID) = mode,
           let context = toolContext,
           let body = context.stepEdit == nil ? session.document.body(with: bodyID) : faceToolSource(context) {
            let mesh = body.render
            let matrix = body.transform.matrixFloat
            var triangles: [SIMD3<Float>] = []
            for t in context.faceTriangles where t < mesh.triangleCount {
                for k in 0..<3 {
                    let index = Int(mesh.indices[t * 3 + k])
                    let world = matrix * SIMD4(mesh.positions[index], 1)
                    triangles.append(SIMD3(world.x, world.y, world.z))
                }
            }
            if !triangles.isEmpty {
                // A pale blue, mostly opaque — the selected face reads clearly
                // against the neutral body and
                // the saturated blue push/pull arrow stands out on top of it.
                scene.profileFills.append(SketchFillBatch(
                    triangles: triangles,
                    color: SIMD4(0.50, 0.74, 1.0, 0.62)
                ))
            }
        }

        // Faces picked while visualizing: a light tint, so a material put on
        // them shows through, and an outline, so the pick shows on a body
        // of any colour. Found again from where they were picked, in case
        // the mesh changed since (undo).
        if visualizeActive, !visualizeFaces.isEmpty {
            var triangles: [SIMD3<Float>] = []
            var outline: [SIMD3<Float>] = []
            for face in visualizeFaces {
                guard let body = session.document.body(with: face.bodyID) else { continue }
                let mesh = body.render
                let matrix = body.transform.matrixFloat
                func world(_ p: SIMD3<Float>) -> SIMD3<Float> {
                    let w = matrix * SIMD4(p, 1)
                    return SIMD3(w.x, w.y, w.z)
                }
                let picked = FaceMaterialKit.seed(in: mesh, point: face.point, normal: face.normal)
                    .flatMap { FaceMaterialKit.region(in: mesh, seedTriangle: $0) } ?? []
                for t in picked {
                    for k in 0..<3 { triangles.append(world(mesh.positions[Int(mesh.indices[t * 3 + k])])) }
                }
                for (a, b) in FaceMaterialKit.boundary(of: picked, in: mesh) {
                    outline += [world(a), world(b)]
                }
            }
            if !triangles.isEmpty {
                scene.profileFills.append(SketchFillBatch(triangles: triangles, color: SIMD4(0.16, 0.55, 1.0, 0.22)))
                scene.sketchLines.append(SketchLineBatch(segments: outline, color: SIMD4(0.16, 0.55, 1.0, 1)))
            }
        }

        // Selected blend edges (Chamfer/Fillet): draw the picked edges as thick
        // vivid-blue world lines so the user sees the selection set.
        if case .pickingBlendEdges = mode, let bodyID = blendBodyID,
           let body = session.document.body(with: bodyID) {
            let matrix = body.transform.matrixFloat
            var segs: [SIMD3<Float>] = []
            for edge in blendSelectedEdges {
                for p in [edge.start, edge.end] {
                    let w = matrix * SIMD4(p, 1)
                    segs.append(SIMD3(w.x, w.y, w.z))
                }
            }
            if !segs.isEmpty {
                scene.sketchLines.append(SketchLineBatch(
                    segments: segs, color: SIMD4(0.16, 0.55, 1.0, 1)))
            }
        }

        // Edges and faces picked together, with no tool armed.
        appendMixedPickHighlights(to: &scene)

        // Loft: every picked section, filled and outlined over the preview.
        appendLoftSectionHighlights(to: &scene)

        // Sweep: the picked path, over the preview it makes.
        if case .sweep(let spine, _)? = toolContext?.kind, spine.count >= 2 {
            let points = spine.map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }
            scene.sketchLines.append(SketchLineBatch(
                segments: zip(points, points.dropFirst()).flatMap { [$0, $1] }, color: SIMD4(0.16, 0.55, 1.0, 1)))
        }

        // Pull arrow — computed by `pullArrowState` (NOT inline here) so the
        // gizmo overlay and drag hit-tests can re-read it per camera move
        // without re-assembling this entire scene (2026-08-25 review, S2).
        scene.pullArrow = pullArrowState

        // The move/rotate gizmo is drawn by the 2D `MoveGizmoOverlay` (flat
        // arrows like the extrude handle, curved double-headed rotate arrows),
        // NOT the Metal mesh — so `scene.gizmo` stays nil. Hit-testing still
        // runs off `gizmoOrigin` in the viewport, so drags are unaffected.

        // Sketch overlay: committed entities dark, in-progress accent blue,
        // selected entities accent orange. The sketch BEING EDITED renders its
        // committed entities by definition state (plan §C4): GREEN when fully
        // defined, BLUE when under-defined.
        // Near-black vanishes on the dark canvas: there the sketches not being
        // edited draw blue.
        let committedColor = darkCanvas
            ? SIMD4<Float>(0.30, 0.48, 1.0, 1) : SIMD4<Float>(0.15, 0.17, 0.20, 1)
        let pendingColor = SIMD4<Float>(0.20, 0.48, 0.95, 1)
        // Paired native line/arc selections are orange; under-defined geometry
        // stays blue. Do not conflate selected edges with construction previews
        // or the separate manipulation control.
        let selectedColor = mode.sketchTool == nil || sketchSelectionPicked
            ? SIMD4<Float>(1.0, 0.60, 0.0, 1) : pendingColor
        let definedColor = Self.definedSketchColor
        let underDefinedColor = Self.underDefinedSketchColor
        // Hidden sketches are skipped — except the one being edited.
        let activeSketchID: SketchID? = {
            if case .sketching(let id, _) = mode { return id }
            return nil
        }()
        // A step edited from History shows its sketches, hidden or not, so a
        // profile taken out can be seen and picked again.
        let stepEditSketchIDs = self.stepEditSketchIDs
        for sketch in session.document.sketches
        where !sketch.isHidden || sketch.id == activeSketchID || stepEditSketchIDs.contains(sketch.id) {
            // Construction (reference) entities render dashed (spec §3.3).
            let construction = sketch.constructionEntityIDs
            // A spline a stroke is extending draws ghosted (below), under
            // the live curve, instead of in its normal pass.
            let ghostID = sketch.id == activeSketchID ? splineStroke?.entityID : nil
            // Outside the sketch, lines that bound only used-up regions go.
            let consumed = sketch.id == activeSketchID || stepEditSketchIDs.contains(sketch.id)
                ? [] : consumedEntityIDs(of: sketch)
            let drawn = sketch.entities.filter { $0.id != ghostID && !consumed.contains($0.id) }
            if let ghostID, let ghost = sketch.entities.first(where: { $0.id == ghostID }) {
                scene.sketchLines.append(SketchLineBatch(
                    segments: SketchTessellator.segments(for: [ghost], on: sketch.plane),
                    color: Self.splineGhostColor(darkCanvas: darkCanvas)))
            }
            // Outside sketch mode a selected spline shows its design points.
            if activeSketchID == nil, mode == .idle, sketch.id == modelSplineEditSketch?.id {
                for (entity, design) in sketchSplineDesigns(in: sketch)
                where selectedSketchEntityIDs.contains(entity.id) {
                    let overlay = splineDesignOverlay(entity: entity, design: design, in: sketch,
                                                      curveColor: selectedColor)
                    scene.sketchLines += overlay.lines
                    scene.profileFills += overlay.fills
                }
            }
            let unselected = drawn.filter { !selectedSketchEntityIDs.contains($0.id) }
            // Per-entity definition state, only for the sketch being edited —
            // from the memo; a miss solves in the background, never here.
            let definition = (sketch.id == activeSketchID)
                ? sketchDefinitionReport(for: sketch) : nil
            let states = definition?.states
            func committedColorFor(_ id: UUID) -> SIMD4<Float> {
                guard let states else { return committedColor }
                return (states[id] ?? false) ? definedColor : underDefinedColor
            }
            func appendRectangleEdges(_ entity: SketchEntity) {
                for index in 0..<4 {
                    guard let edge = RectangleConstruction.axisEdge(entity, index: index) else { continue }
                    let color = definition?.rectangleEdges[entity.id].map {
                        $0[index] ? definedColor : underDefinedColor
                    } ?? committedColorFor(entity.id)
                    let line = SketchEntity.line(id: entity.id, a: edge.a, b: edge.b)
                    let segments = construction.contains(entity.id)
                        ? SketchTessellator.dashedSegments(for: [line], on: sketch.plane, worldUnitsPerPoint: worldPerPoint)
                        : SketchTessellator.segments(for: [line], on: sketch.plane)
                    scene.sketchLines.append(SketchLineBatch(segments: segments, color: color))
                }
            }
            let axisRectangles = unselected.filter { definition?.rectangleEdges[$0.id] != nil }
            for entity in axisRectangles { appendRectangleEdges(entity) }
            // Solid committed entities, grouped by state color.
            let regularUnselected = unselected.filter { !construction.contains($0.id) && !axisRectangles.contains($0) }
            for (color, group) in Dictionary(grouping: regularUnselected, by: { committedColorFor($0.id) }) {
                let segs = SketchTessellator.segments(for: group, on: sketch.plane)
                if !segs.isEmpty {
                    scene.sketchLines.append(SketchLineBatch(segments: segs, color: color))
                }
            }
            // Dashed construction entities, grouped by state color.
            let constructionUnselected = unselected.filter { construction.contains($0.id) && !axisRectangles.contains($0) }
            for (color, group) in Dictionary(grouping: constructionUnselected, by: { committedColorFor($0.id) }) {
                let segs = SketchTessellator.dashedSegments(for: group, on: sketch.plane, worldUnitsPerPoint: worldPerPoint)
                if !segs.isEmpty {
                    scene.sketchLines.append(SketchLineBatch(segments: segs, color: color))
                }
            }
            let selected = drawn.filter { selectedSketchEntityIDs.contains($0.id) }
            let edgeSelected = selected.filter { selectedAxisRectangleEdge?.id == $0.id && selectedSketchEntityIDs.count == 1 }
            for entity in edgeSelected {
                guard let pick = selectedAxisRectangleEdge,
                      let edge = RectangleConstruction.axisEdge(entity, index: pick.index) else { continue }
                appendRectangleEdges(entity)
                // A picked edge is an explicit selection: orange even with the
                // Rectangle tool armed (the whole new rectangle stays blue).
                scene.sketchLines.append(SketchLineBatch(
                    segments: SketchTessellator.segments(for: [.line(id: entity.id, a: edge.a, b: edge.b)], on: sketch.plane),
                    color: SIMD4<Float>(1.0, 0.60, 0.0, 1)))
            }
            let regularSelected = selected.filter { !construction.contains($0.id) && !edgeSelected.contains($0) }
            if !regularSelected.isEmpty {
                scene.sketchLines.append(SketchLineBatch(
                    segments: SketchTessellator.segments(for: regularSelected, on: sketch.plane),
                    color: selectedColor
                ))
            }
            let constructionSelected = selected.filter { construction.contains($0.id) }
            if !constructionSelected.isEmpty {
                scene.sketchLines.append(SketchLineBatch(
                    segments: SketchTessellator.dashedSegments(
                        for: constructionSelected, on: sketch.plane, worldUnitsPerPoint: worldPerPoint
                    ),
                    color: selectedColor
                ))
            }
            // Tangent may contact an arc's supporting circle outside its
            // visible span. Native shows the complementary arc as a violet
            // dashed guide, never as selectable/profile-producing geometry.
            if activeSketchID == sketch.id {
                var guided = Set<UUID>()
                for constraint in sketch.constraints where constraint.kind == .tangent {
                    guard annotationIsVisible(refs: constraint.refs,
                        alwaysShow: AppSettings.shared.alwaysShowConstraints,
                        explicitlySelected: selectedConstraintID == constraint.id) else { continue }
                    let ids = Set(constraint.refs.map(\.entityID))
                    let operands = sketch.entities.filter { ids.contains($0.id) }
                    guard let arc = operands.first(where: { if case .arc = $0 { return true }; return false }),
                          let circle = operands.first(where: { if case .circle = $0 { return true }; return false }),
                          case let .arc(id, center, radius, start, end) = arc,
                          case let .circle(_, otherCenter, otherRadius) = circle,
                          !guided.contains(id) else { continue }
                    // An internally tangent smaller arc contacts the far side
                    // of its supporting circle, away from the larger center.
                    let reverseRay = constraint.circleTangency == .internalContact && radius < otherRadius
                    let ray = reverseRay ? center - otherCenter : otherCenter - center
                    guard simd_length(ray) > 1e-9 else { continue }
                    let sweep = SketchEntity.arcSweep(startAngle: start, endAngle: end)
                    let offset = SketchEntity.arcSweep(startAngle: start, endAngle: atan2(ray.y, ray.x))
                    guard sweep > 1e-9, offset > sweep + 1e-9 else { continue }
                    guided.insert(id)
                    let extensionArc = SketchEntity.arc(id: id, center: center, radius: radius,
                                                       startAngle: end, endAngle: start)
                    scene.sketchLines.append(SketchLineBatch(
                        segments: SketchTessellator.dashedSegments(for: [extensionArc], on: sketch.plane,
                                                                  worldUnitsPerPoint: worldPerPoint),
                        color: SIMD4<Float>(0.55, 0.30, 0.95, 1)))
                }
            }
            // While sketching, native leaves unselected closed regions clear,
            // including reference profiles belonging to other sketch items.
            // An armed profile tool adds its explicit selection fill below;
            // do not tint every region merely because its boundary is closed.
            // Orbited out of the flat view, the open sketch's own regions
            // fill again: they read as shapes, and a tap inside one leaves
            // the sketch with Extrude armed (`handleSketchTap`).
            if activeSketchID == nil || (sketch.id == activeSketchID && sketchRegionsShown) {
                let armedForSketch: [Profile]
                if let context = toolContext, case .extrude = context.kind, context.pickedProfiles.count > 1 {
                    armedForSketch = context.pickedProfiles
                        .filter { $0.sketchID == sketch.id }
                        .map { $0.input.profile }
                } else if let context = toolContext, context.sketchID == sketch.id {
                    armedForSketch = [context.profile] + context.extraProfiles.map(\.profile)
                } else {
                    armedForSketch = []
                }
                scene.profileFills.append(contentsOf: fillBatches(for: sketch, excluding: armedForSketch))
            }
        }
        // The regions an armed profile tool is working on read stronger than
        // the rest: the first one and every extra one tapped in afterwards.
        // Without this a second region joined the extrude (its volume proved
        // it) with no visible sign that the tap had landed.
        if let context = toolContext, case .extrude = context.kind, context.pickedProfiles.count > 1 {
            // Several picked: each on its own sketch's plane.
            let armedColor = Self.selectedProfileFillColor
            for pick in context.pickedProfiles
            where session.document.sketches.contains(where: { $0.id == pick.sketchID }) {
                let triangles = SketchTessellator.fillTriangles(
                    for: pick.input.profile, holes: pick.input.holes, on: pick.input.plane)
                if !triangles.isEmpty {
                    scene.profileFills.append(SketchFillBatch(triangles: triangles, color: armedColor))
                }
            }
        } else if let context = toolContext, let sketchID = context.sketchID,
           let sketch = session.document.sketches.first(where: { $0.id == sketchID }) {
            let armedColor = Self.selectedProfileFillColor
            for entry in [(context.profile, context.holes)] + context.extraProfiles.map({ ($0.profile, $0.holes) }) {
                let triangles = SketchTessellator.fillTriangles(
                    for: entry.0, holes: entry.1, on: sketch.plane)
                if !triangles.isEmpty {
                    scene.profileFills.append(SketchFillBatch(triangles: triangles, color: armedColor))
                }
            }
        }
        if case .sketching(let activeID, _) = mode,
           let sketch = session.document.sketches.first(where: { $0.id == activeID }) {
            let pendings = [pendingEntity].compactMap { $0 } + rectanglePreview
            if !pendings.isEmpty {
                // A released three-point baseline is the active construction
                // edge (native orange), not a new blue stroke or committed edge.
                let releasedRectangleBaseline = rectangleType == .threePoint
                    && rectangleBaseline != nil && rectanglePreview.count == 1
                // Construction mode: the stroke being drawn is already
                // dashed, as the construction geometry it will become.
                scene.sketchLines.append(SketchLineBatch(
                    segments: sketchConstructionMode
                        ? SketchTessellator.dashedSegments(for: pendings, on: sketch.plane,
                                                           worldUnitsPerPoint: worldPerPoint)
                        : SketchTessellator.segments(for: pendings, on: sketch.plane),
                    color: releasedRectangleBaseline ? SIMD4<Float>(1.0, 0.60, 0.0, 1) : pendingColor
                ))
                let arcReferences = pendings.compactMap { entity -> SketchEntity? in
                    guard case let .arc(_, center, radius, _, _) = entity, radius > 1e-6 else { return nil }
                    return .circle(id: UUID(), center: center, radius: radius)
                }
                if !arcReferences.isEmpty {
                    scene.sketchLines.append(SketchLineBatch(
                        segments: SketchTessellator.segments(for: arcReferences, on: sketch.plane),
                        color: SIMD4<Float>(0.45, 0.55, 0.95, 0.35)
                    ))
                }
            }
            // Every spline with a design shows it while sketching: a control
            // spline's dashed polygon and vertices, a fit spline's points, in
            // the construction colour; picked points in orange, and the
            // tangent handle of a single picked fit point.
            let knobRadius = 4 * worldPerPoint
            let constructionColor = Self.splineConstructionColor(darkCanvas: darkCanvas)
            if !splinePreviewPoints.isEmpty {
                // The spline being drawn: its vertex dots, and in Control
                // mode the dashed polygon including the live leg.
                if splineType == .control, splinePreviewPoints.count >= 2 {
                    let polygon = zip(splinePreviewPoints, splinePreviewPoints.dropFirst()).map { a, b in
                        SketchEntity.line(id: UUID(), a: a, b: b)
                    }
                    scene.sketchLines.append(SketchLineBatch(
                        segments: SketchTessellator.dashedSegments(for: polygon, on: sketch.plane,
                                                                  worldUnitsPerPoint: worldPerPoint),
                        color: constructionColor))
                }
                let dots = splinePreviewPoints.map { SketchEntity.circle(id: UUID(), center: $0, radius: knobRadius) }
                scene.sketchLines.append(SketchLineBatch(
                    segments: SketchTessellator.segments(for: dots, on: sketch.plane), color: constructionColor))
            }
            for (entity, design) in sketchSplineDesigns(in: sketch) where entity.id != splineStroke?.entityID {
                let curveColor = selectedSketchEntityIDs.contains(entity.id) ? selectedColor : underDefinedColor
                let overlay = splineDesignOverlay(entity: entity, design: design, in: sketch,
                                                  curveColor: curveColor)
                scene.sketchLines += overlay.lines
                scene.profileFills += overlay.fills
            }
            // Offset Edge (spec §1.9): the picked source entities read as
            // selected, and the offset result previews in the pending colour
            // so it is legible as not-yet-committed geometry.
            if case .offset = mode.sketchTool {
                let sources = sketchOffsetSourceEntities
                if !sources.isEmpty {
                    scene.sketchLines.append(SketchLineBatch(
                        segments: SketchTessellator.segments(for: sources, on: sketch.plane),
                        // The picked source reads orange (native picked edge).
                        color: SIMD4<Float>(1.0, 0.60, 0.0, 1)
                    ))
                }
                if !sketchOffsetPreview.isEmpty {
                    scene.sketchLines.append(SketchLineBatch(
                        segments: SketchTessellator.segments(
                            for: sketchOffsetPreview, on: sketch.plane
                        ),
                        color: pendingColor
                    ))
                }
            }
            if mode.sketchTool == .rect,
               let anchor = rectangleBaseline?.a ?? sketchStrokeStart {
                scene.sketchLines.append(SketchLineBatch(
                    segments: Self.anchorMarkerSegments(at: anchor, on: sketch.plane),
                    color: pendingColor))
            }
            // Live auto-constraint guides (plan §B): violet reference lines for
            // the relationships being inferred for the in-progress stroke.
            if !activeGuides.isEmpty {
                let guideColor = SIMD4<Float>(0.55, 0.30, 0.95, 1)
                var segs: [SIMD3<Float>] = []
                for guide in activeGuides {
                    let a = sketch.plane.toWorld(guide.a)
                    let b = sketch.plane.toWorld(guide.b)
                    segs.append(SIMD3<Float>(Float(a.x), Float(a.y), Float(a.z)))
                    segs.append(SIMD3<Float>(Float(b.x), Float(b.y), Float(b.z)))
                }
                scene.sketchLines.append(SketchLineBatch(segments: segs, color: guideColor, isGuide: true))
            }
        }

        // Pattern ghost preview (plan §B5): translucent body instances, or
        // accent-blue entity copies for sketch-profile patterns.
        if case .patterning = mode, let state = patternState {
            if state.linear != nil {
                appendLinearPatternGhosts(to: &scene)
            } else if state.circular != nil {
                appendCircularPatternGhosts(to: &scene)
            } else if state.path != nil {
                appendPathPatternGhosts(to: &scene)
            } else if state.bodyID != nil, let body = patternSourceBody(state) {
                let transforms = patternTransforms(state).dropFirst()
                for body in [body] + state.extraSources {
                    for transform in transforms {
                        scene.bodies.append(BodyDrawable(
                            id: body.id,
                            renderMesh: body.render,
                            edges: body.edges,
                            meshRevision: body.meshRevision,
                            modelMatrix: Self.composedPatternTransform(
                                transform, base: body.transform
                            ).matrixFloat,
                            baseColor: SIMD4(0.72, 0.74, 0.78, 1),
                            selectionState: SelectionStatePreview.rawValue,
                            isTranslucent: true
                        ))
                    }
                }
            } else if let sketchID = state.sketchID,
                      let sketch = session.document.sketches.first(where: { $0.id == sketchID }) {
                let entities = sketch.entities.filter { state.entityIDs.contains($0.id) }
                var ghosts: [SketchEntity] = []
                for transform in sketchPatternTransforms(state).dropFirst() {
                    for entity in entities {
                        ghosts.append(contentsOf: PatternKit.transformed(entity, by: transform))
                    }
                }
                if !ghosts.isEmpty {
                    scene.sketchLines.append(SketchLineBatch(
                        segments: SketchTessellator.segments(for: ghosts, on: sketch.plane),
                        color: pendingColor
                    ))
                }
            }
        }

        appendBodyStepDrawables(to: &scene)
        appendMirrorToolDrawables(to: &scene)
        appendScaleToolDrawables(to: &scene)
        appendTranslateToolDrawables(to: &scene)

        // Construction planes: translucent bordered quads (spec §6.1).
        // An Items-selected plane takes the accent colour.
        let selectedPlaneID = selectedPlane?.id
        for plane in session.document.planes where !plane.isHidden {
            let selected = plane.id == selectedPlaneID
            appendPlaneQuad(
                plane.plane, size: plane.size,
                fill: selected ? SIMD4(0.0, 0.52, 1.0, 0.22) : SIMD4(0.45, 0.58, 0.80, 0.16),
                border: selected ? SIMD4(0.0, 0.52, 1.0, 1) : SIMD4(0.45, 0.58, 0.80, 0.85),
                into: &scene
            )
        }
        // Pinned measurements (spec §16.3): their spans and angle arms, in
        // the measure accent, unless View ▸ Show Pinned Measurements is off.
        if showPinnedMeasurements, !session.document.pinnedMeasurements.isEmpty {
            let segments = session.document.pinnedMeasurements.flatMap { livePin($0).pin.segments }
                .map { SIMD3<Float>(Float($0.x), Float($0.y), Float($0.z)) }
            scene.sketchLines.append(SketchLineBatch(segments: segments, color: SIMD4(0.0, 0.52, 1.0, 0.85)))
        }
        // Construction axes (spec §6.2), and the one being placed, all alike.
        scene.axes = (session.document.axes.filter { !$0.isHidden } + [pendingAxisPreview].compactMap { $0 })
            .map(AxisDrawable.init)
        appendRotateAroundAxisDrawables(into: &scene)
        appendToolReferenceAxes(into: &scene)

        // Construct ▸ Plane preview, green so it reads apart from its picks
        // (highlighted in blue below).
        if let pending = pendingPlanePreview {
            appendPlaneQuad(
                pending.plane, size: pending.size,
                fill: SIMD4(0.20, 0.70, 0.35, 0.24),
                border: SIMD4(0.20, 0.70, 0.35, 0.95),
                into: &scene
            )
        }

        // Inserted reference images (plan §B10): textured quads, plus an
        // accent outline around the selected one.
        for image in session.document.images where !image.isHidden {
            let plane = image.plane
            let origin = SIMD3<Float>(
                Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z)
            )
            scene.imageQuads.append(ImageQuadDrawable(
                id: image.id.raw,
                origin: origin,
                xAxis: SIMD3(Float(plane.xAxis.x), Float(plane.xAxis.y), Float(plane.xAxis.z)),
                yAxis: SIMD3(Float(plane.yAxis.x), Float(plane.yAxis.y), Float(plane.yAxis.z)),
                width: Float(image.width),
                height: Float(image.height),
                opacity: Float(image.opacity),
                textureData: image.imageData
            ))
            if image.id == selectedImageID {
                let hw = image.width / 2
                let hh = image.height / 2
                let corners = [
                    SIMD2(-hw, -hh), SIMD2(hw, -hh), SIMD2(hw, hh), SIMD2(-hw, hh),
                ].map { (corner: SIMD2<Double>) -> SIMD3<Float> in
                    let world = plane.toWorld(corner)
                    return SIMD3(Float(world.x), Float(world.y), Float(world.z))
                }
                scene.sketchLines.append(SketchLineBatch(
                    segments: [corners[0], corners[1], corners[1], corners[2],
                               corners[2], corners[3], corners[3], corners[0]],
                    color: SIMD4(0.0, 0.52, 1.0, 1)
                ))
            }
        }

        // Plane pickers while a sketch tool waits for its plane, while the
        // Split tool waits for a cutter plane, while Section View waits for
        // its plane, or while Insert Image waits for its target plane.
        switch mode {
        case .pickingSketchPlane, .pickingSplitCutter, .pickingSectionPlane, .pickingImagePlane,
             .pickingMirrorPlane, .editingMirrorStep:
            // Origin tiles go in unscaled: the renderer resolves their size
            // per frame from its camera (see `worldPlaneTiles`).
            scene.planePickers = PlanePicking.originTiles + constructionPlaneTiles
            scene.originPlaneSide = lockedOriginTileSide
        case .pickingMirrorSource:
            if armedMirrorTool != nil {
                scene.planePickers = PlanePicking.originTiles + constructionPlaneTiles
                scene.originPlaneSide = lockedOriginTileSide
            }
        case .pickingPlaneReferences, .pickingAxisReferences:
            // Construct ▸ Plane or Axis waiting for a face or plane: the
            // origin tiles, so an origin plane is something seen, never a
            // guess. Construction planes are already drawn as quads above.
            if originTilesActive {
                scene.planePickers = PlanePicking.originTiles
                scene.originPlaneSide = lockedOriginTileSide
            }
            appendConstructionPickHighlights(into: &scene)
        default:
            break
        }

        // Display mode + Section View (spec §16, plan §B11/§B12).
        scene.displayMode = displayMode
        scene.showHiddenEdges = showHiddenEdges
        scene.groundShadow = groundShadowEnabled
        if visualizeActive {
            let environment = visualizationEnvironment
            scene.visualization = VisualizationLighting(environment)
            scene.groundShadow = groundShadowEnabled || environment.groundShadow
        }
        scene.toolPreviewOpacity = Float(AppSettings.shared.toolPreviewOpacity)
        if let section = sectionState {
            let plane = section.plane
            let n = simd_normalize(section.basePlane.normal)
            let keep = section.flipped ? -n : n
            scene.sectionPlane = SectionPlaneState(
                point: SIMD3(Float(plane.origin.x), Float(plane.origin.y), Float(plane.origin.z)),
                normal: SIMD3(Float(keep.x), Float(keep.y), Float(keep.z))
            )
            // The plane rectangle, nudged a hair to the kept side so its own
            // fill/border survive the clip test in the sketch shaders.
            var quadPlane = plane
            quadPlane.origin += keep * 1e-3
            appendPlaneQuad(
                quadPlane, size: section.size,
                fill: SIMD4(0.0, 0.52, 1.0, section.sectionOnly ? 0.04 : 0.10),
                border: SIMD4(0.0, 0.52, 1.0, 0.85),
                into: &scene
            )
            // Caps: each body's cut drawn solid, in its own color (a distinct
            // hue while it still has the default color), red where bodies
            // overlap. Nudged to the kept side like the rectangle.
            let cutBodies = sectionCutBodies(of: scene)
            let caps = sectionCaps(plane: plane, bodies: cutBodies)
            let interfering = SectionCapKit.interfering(caps.map(\.cap.regions))
            let nudge = SIMD3<Float>(keep * 2e-3)
            for (i, entry) in caps.enumerated() where !entry.cap.outline.isEmpty {
                let color: SIMD4<Float>
                if interfering.contains(i) {
                    color = SectionCapKit.interferenceColor
                } else if let material = session.document.body(with: entry.id)?.material {
                    var own = SIMD4<Float>(material.baseColor)
                    own.w = 1
                    color = own
                } else {
                    let index = session.document.bodies.firstIndex { $0.id == entry.id } ?? i
                    color = SectionCapKit.defaultColor(index: index)
                }
                if !entry.cap.triangles.isEmpty {
                    scene.profileFills.append(SketchFillBatch(
                        triangles: entry.cap.triangles.map { $0 + nudge }, color: color))
                }
                scene.sketchLines.append(SketchLineBatch(
                    segments: entry.cap.outline.map { $0 + nudge },
                    color: SIMD4(0.12, 0.13, 0.16, 1)))
            }
            if section.sectionOnly {
                let cut = Set(cutBodies.map(\.id))
                scene.bodies.removeAll { cut.contains($0.id) }
            }
            // The section plane's own pull arrow comes from `pullArrowState`.
        } else if let flat = flatViewCut,
                  let cut = Self.sketchCut(plane: flat.plane, keep: flat.keep, sceneBounds: scene.worldBounds) {
            let plane = flat.plane
            // Flat sketch view: the model on the camera's side of the sketch
            // plane is cut away, and the cut faces are filled just BEHIND the
            // sketch so its lines and fills always draw on top of them.
            scene.sectionPlane = SectionPlaneState(
                point: SIMD3(Float(cut.point.x), Float(cut.point.y), Float(cut.point.z)),
                normal: SIMD3(Float(cut.keep.x), Float(cut.keep.y), Float(cut.keep.z))
            )
            var capPlane = plane
            capPlane.origin += cut.keep * 0.02
            let cutBodies = sectionCutBodies(of: scene)
            for (i, entry) in sectionCaps(plane: capPlane, bodies: cutBodies).enumerated()
            where !entry.cap.outline.isEmpty && !entry.cap.triangles.isEmpty {
                var color: SIMD4<Float>
                if let material = session.document.body(with: entry.id)?.material {
                    color = SIMD4<Float>(material.baseColor)
                } else {
                    let index = session.document.bodies.firstIndex { $0.id == entry.id } ?? i
                    color = SectionCapKit.defaultColor(index: index)
                }
                color.w = 1
                scene.profileFills.append(SketchFillBatch(triangles: entry.cap.triangles, color: color))
            }
        }

        // Picked points as dots, and the lines a point measurement spans.
        scene.pointMarkers = pickPointMarkers
        if case .measuring = mode {
            // Two points: the span. 3-Point Angle: the two arms meeting at
            // the middle pick.
            let picked = measurePoints.map { SIMD3<Float>($0) }
            let spans: [SIMD3<Float>] = switch picked.count {
            case 2: picked
            case 3: [picked[0], picked[1], picked[2], picked[1]]
            default: []
            }
            if !spans.isEmpty {
                scene.sketchLines.append(SketchLineBatch(segments: spans, color: SIMD4(0.0, 0.52, 1.0, 1)))
            }
        }
        addMeasureOverlay(into: &scene)
        addQuickFaceMeasureOverlay(into: &scene)
        return scene
    }

    /// Origin plane pickers resolved for hit-testing at the camera's current
    /// scale and side — the same `gizmoWorldScale(at:)` the renderer applies per frame
    /// (`Renderer.draw`), so what is tapped is what is drawn. Constant on
    /// screen, whatever the zoom (iPad, 2026-09-14); this replaces the
    /// 2026-09-05 rule that sized them to 60 % of the largest body. Without
    /// a viewport (unit tests) they are the 2.3 mm default.
    var worldPlaneTiles: [PlanePickerTile] {
        guard let camera = cameraControl else { return PlanePicking.worldTiles }
        let side = lockedOriginTileSide ?? camera.cameraSide ?? PlanePicking.isometricSide
        let unit = Double(camera.gizmoWorldScale(at: .zero))
        return PlanePicking.originTiles.map { $0.resolved(gizmoUnit: unit, side: side) }
    }

    /// Tappable quads for the document's visible construction planes.
    var constructionPlaneTiles: [PlanePickerTile] {
        session.document.planes.filter { !$0.isHidden }.map { plane in
            let h = plane.size / 2
            return PlanePickerTile(
                planeID: plane.id,
                plane: plane.plane,
                localMin: SIMD2(-h, -h),
                localMax: SIMD2(h, h),
                color: SIMD4(0.45, 0.58, 0.80, 0.30)
            )
        }
    }

    /// Gizmo attach point: a single selected body's pivot, or the shared
    /// centroid of pivots for multi-selections (plan §B13). Whole-body
    /// selections only — face selections use the pull arrow instead. A
    /// selected inserted image (plan §B10) attaches the gizmo at its center.
    var gizmoOrigin: SIMD3<Float>? {
        // Visualization selects bodies to dress, never to move.
        // While Scale is active, its own gizmo replaces Move/Rotate.
        guard !visualizeActive, !scaleEntryActive, scaleTool == nil,
              let base = gizmoBaseOrigin else { return nil }
        return base + activeGizmoPivotOffset
    }

    /// Where the gizmo attaches BEFORE the user repositions it (see
    /// `activeGizmoPivotOffset`).
    var gizmoBaseOrigin: SIMD3<Float>? {
        if let centre = moveStepGizmoCentre { return centre }
        if let image = selectedImage {
            let center = image.plane.origin
            return SIMD3(Float(center.x), Float(center.y), Float(center.z))
        }
        // A selected face shows only the extrude pull-arrow by DEFAULT. The
        // move/scale gizmo appears only after the user picks Move or Scale from
        // the Transform menu — the flow where those are explicit tools,
        // not something a face selection auto-shows.
        if case .faceSelected = mode, faceMoveActive || faceScaleActive || faceRotateActive,
           let context = toolContext {
            if faceMoveActive, translateTool?.showsFaceArrows == false { return nil }
            let c = context.plane.toWorld(context.profile.centroid)
            return SIMD3(Float(c.x), Float(c.y), Float(c.z))
        }
        // Sketch entities selected in model mode (QA-24): the
        // Move/Rotate gizmo shows on them too, at the selection's centre.
        if let centroid = modelSketchSelectionCentroid {
            return SIMD3(Float(centroid.x), Float(centroid.y), Float(centroid.z))
        }
        // Selected construction plane: the gizmo sits at the plane's origin.
        if selection.isEmpty, selectedImage == nil, let plane = selectedPlane {
            let o = plane.plane.origin
            return SIMD3(Float(o.x), Float(o.y), Float(o.z))
        }
        switch mode {
        case .selected, .editingPrimitive:
            break
        default:
            return nil
        }
        // The centre of the selection's world bounding box (combined for
        // several bodies) — where the gizmo sits, and what a
        // rotation spins about. It used to be each body's local origin, the
        // sketch-plane origin an extruded body was born with: the gizmo sat
        // at the base of a box and a rotation swung the box around its
        // base (Jason, iPad, 2026-09-14).
        var lo = SIMD3<Double>(.infinity, .infinity, .infinity)
        var hi = -lo
        var count = 0
        for id in selection {
            guard let body = session.document.body(with: id) else { continue }
            let b = Self.worldBounds(of: body)
            lo = simd_min(lo, SIMD3(b.min.x, b.min.y, b.min.z))
            hi = simd_max(hi, SIMD3(b.max.x, b.max.y, b.max.z))
            count += 1
        }
        guard count > 0 else { return nil }
        let centre = (lo + hi) / 2
        return SIMD3(Float(centre.x), Float(centre.y), Float(centre.z))
    }

    // MARK: - Gizmo pivot (tap the centre to reposition the control)

    /// What a dropped pivot belongs to. Selecting something else — or the same
    /// body's face instead of the body — starts over rather than inheriting the
    /// last drop, so a stale offset can never strand the gizmo off in space.
    struct GizmoPivotOwner: Equatable {
        var bodies: Set<BodyID>
        var face: Bool
        var image: Bool
        var sketchEntities: Set<UUID>
    }

    var currentGizmoPivotOwner: GizmoPivotOwner {
        var face = false
        if case .faceSelected = mode { face = true }
        return GizmoPivotOwner(bodies: selection, face: face, image: selectedImage != nil,
                               sketchEntities: selectedSketchEntityIDs)
    }

    /// Where the user dropped the gizmo, as an offset from `gizmoBaseOrigin`.
    /// Repositioning moves the CONTROL only — the bodies stay where they are —
    /// which is how you line an axis up with a corner before moving.
    var gizmoPivotOffset: SIMD3<Float> = .zero
    var gizmoPivotOwner: GizmoPivotOwner?
    var gizmoPivotArmed = false

    /// True once the pivot has been tapped: the dot becomes a crosshair and a
    /// drag on it repositions the gizmo instead of orbiting the camera.
    var gizmoRepositionArmed: Bool {
        gizmoPivotArmed && gizmoPivotOwner == currentGizmoPivotOwner
    }

    /// The offset in force right now — zero unless it belongs to what is
    /// selected at this moment.
    private var activeGizmoPivotOffset: SIMD3<Float> {
        gizmoPivotOwner == currentGizmoPivotOwner ? gizmoPivotOffset : .zero
    }

    /// True when the gizmo has been dragged off its natural attach point.
    var gizmoPivotIsOffset: Bool { activeGizmoPivotOffset != .zero }

    // MARK: - Gizmo orientation (Auto-Orient, spec §5.1)

    /// Orient badge: line the gizmo's axes up with the selection — a body's
    /// own axes (so a turned part moves along its length), a face's edge and
    /// normal, an image's or a sketch's plane — instead of the world's.
    var gizmoAutoOrient = false

    /// The frame captured when a move began, so the handles hold still while
    /// the selection turns under them.
    var moveGizmoBasis: GizmoBasis?

    /// The gizmo's axes right now.
    var gizmoBasis: GizmoBasis {
        moveGizmoBasis ?? naturalGizmoBasis
    }

    /// True when Auto-Orient changes anything for this selection.
    var gizmoCanAutoOrient: Bool {
        gizmoOrigin != nil && !selectionGizmoBasis.isWorld
    }

    private var naturalGizmoBasis: GizmoBasis {
        gizmoAutoOrient ? selectionGizmoBasis : .world
    }

    /// The frame of what is selected.
    private var selectionGizmoBasis: GizmoBasis {
        if isEditingMoveStep, let move = moveStep { return .rotation(move.placement.rotation) }
        if let image = selectedImage {
            return GizmoBasis.frame(z: image.plane.normal, x: image.plane.xAxis) ?? .world
        }
        if case .faceSelected = mode, let context = toolContext {
            return GizmoBasis.frame(z: context.plane.normal, x: context.plane.xAxis) ?? .world
        }
        if modelSketchSelectionCentroid != nil,
           let sketch = session.document.sketches.first(where: { sketch in
               sketch.entities.contains { selectedSketchEntityIDs.contains($0.id) }
           }) {
            return GizmoBasis.frame(z: sketch.plane.normal, x: sketch.plane.xAxis) ?? .world
        }
        if let first = selection.first, let body = session.document.body(with: first) {
            return .rotation(body.transform.rotation)
        }
        return .world
    }

    // MARK: - Move drags (gizmo)

    var moveBefore: [BodyID: Transform3D]?
    /// The rotation centre for the move in flight: the gizmo's position when
    /// the move began. Captured once, because the gizmo follows the bounding
    /// box, which itself shifts as an asymmetric body turns.
    var moveRotationPivot: SIMD3<Double>?

    /// Copy pill (spec §5.1, `GizmoOptionsOverlay`): while on, every gizmo
    /// drag or typed move duplicates the selection and moves the copy (the
    /// selection becomes the copy). Stays on until switched off, until
    /// nothing copyable is selected any more (`dropCopyIfNothingCopyable`),
    /// or a face drag / the sketch Move or rotate tool ends it.
    var copyOnDrag = false {
        didSet {
            // A sketch rotation previews the copy it will commit.
            if oldValue != copyOnDrag, rotateAxisState?.sketchBaselines.isEmpty == false {
                applyRotateAxisPreview()
            }
        }
    }

    /// Copy switches itself off once nothing copyable (body, image, sketch
    /// shape) is selected. Called from the selection properties' didSets on
    /// a change to empty, so going from a body to its copy keeps it on.
    func dropCopyIfNothingCopyable() {
        guard copyOnDrag, !holdsCopyDuringSwitch, selection.isEmpty, selectedImageID == nil,
              selectedSketchEntityIDs.isEmpty else { return }
        copyOnDrag = false
    }

    /// What is selected is being switched: Copy waits for the outcome.
    @ObservationIgnored private var holdsCopyDuringSwitch = false

    /// A tap or an Items row clears one kind of selection before it sets
    /// another: run it here, so Copy is judged on what ends up selected.
    func switchingSelection(_ change: () -> Void) {
        let outer = holdsCopyDuringSwitch
        holdsCopyDuringSwitch = true
        change()
        holdsCopyDuringSwitch = outer
        dropCopyIfNothingCopyable()
    }

    /// The duplicates the drag in flight made (Copy on), and what was
    /// selected before: a drag that moves nothing takes them back.
    struct DragCopy {
        var bodies: Set<BodyID> = []
        var image: InsertedImageID?
        var selection: Set<BodyID>
        var selectionOrder: [BodyID]
        var pick: MixedPick
        var mode: EditorMode
        var selectedImageID: InsertedImageID?
    }
    @ObservationIgnored var dragCopy: DragCopy?

    /// Transform ▸ Move is armed for the sketch entities picked in model mode
    /// (set by `beginMoveTool` and Exit Sketch): the Move/Rotate gizmo is up
    /// and the palette shows the tool as selected. Cleared when the selection
    /// empties or another mode starts.
    var modelSketchMoveToolArmed = false {
        // However the sketch Move tool ends, its Copy ends with it, unless a
        // body or an image is what is selected now: Copy goes on with that.
        didSet {
            if oldValue, !modelSketchMoveToolArmed, !holdsCopyDuringSwitch,
               selection.isEmpty, selectedImageID == nil { copyOnDrag = false }
        }
    }

    /// A palette group (by id, e.g. "Transform") the tool palette should open
    /// as a column; the palette consumes it (sets it back to nil).
    var openPaletteGroupRequest: String?

    /// World-space delta of the gizmo drag in flight — what the on-gizmo
    /// distance pill reads. nil when no handle is being dragged.
    var moveDragDelta: SIMD3<Float>?

    /// Live state for a gizmo drag that MOVES a selected face (deforming the
    /// solid), as opposed to translating a whole body. Everything is captured
    /// in WORLD space at drag start so each frame recomputes from the immutable
    /// source — the gizmo delta is world-space too.
    struct FaceMoveSession {
        let bodyID: BodyID
        let source: Body
        let context: ToolContext
        let sourceLocalMesh: Euclid.Mesh
        let pivot: SIMD3<Double>
        let worldMesh: Euclid.Mesh
        let worldFace: FaceTopology.PlanarFace
        /// Which vertices the drag moves — `worldMesh` and `worldFace` are
        /// fixed for the whole gesture, so this is resolved once here instead
        /// of on every frame (see `KernelOps.FaceVertexMask`). Used by the
        /// COMMIT, which still deforms through Euclid.
        let faceMask: KernelOps.FaceVertexMask
        /// Preview buffers: the source render mesh already shifted into the
        /// body's local space (world minus pivot), the indices of the vertices
        /// the drag translates, and the edge overlay to reuse. A preview frame
        /// is then a copy of `positions` with `delta` added at those indices —
        /// see `KernelOps.faceVertexIndices`.
        let previewRender: RenderMesh
        let previewMovedVertices: [Int]
        let previewEdges: FeatureEdgeSet
    }
    var faceMoveSession: FaceMoveSession?
    /// The world delta the face-move drag last applied (drives the commit).
    var faceMoveLastDelta: SIMD3<Float> = .zero
    /// Bumped every preview frame so the GPU re-uploads the deforming mesh.
    var faceMovePreviewRevision: UInt64 = 0

    // MARK: - Face scale (Scale tool on a selected face → taper the solid)

    /// Live state for a gizmo drag that SCALES a selected face. Mirrors
    /// `FaceMoveSession`; captured in world space at drag start.
    struct FaceScaleSession {
        let bodyID: BodyID
        let source: Body
        let context: ToolContext
        let sourceLocalMesh: Euclid.Mesh
        let pivot: SIMD3<Double>
        let worldMesh: Euclid.Mesh
        let worldFace: FaceTopology.PlanarFace
        /// Resolved once for the gesture — same reason as `FaceMoveSession`.
        let faceMask: KernelOps.FaceVertexMask
        /// Preview buffers, as in `FaceMoveSession`; `previewCenter` is the
        /// face centroid in the same (pivot-shifted) space as the positions.
        let previewRender: RenderMesh
        let previewMovedVertices: [Int]
        let previewEdges: FeatureEdgeSet
        let previewCenter: SIMD3<Float>
    }
    var faceScaleSession: FaceScaleSession?
    var faceScaleLastFactor: Double = 1
    /// Bumped every preview frame so the GPU re-uploads the deforming mesh.
    var faceScalePreviewRevision: UInt64 = 0

    // MARK: - Face rotate (Rotate tool on a selected face → tilt/twist the solid)

    /// Live state for a gizmo ring drag that ROTATES a selected face. Mirrors
    /// `FaceScaleSession`; captured in world space at drag start.
    struct FaceRotateSession {
        let bodyID: BodyID
        let source: Body
        let context: ToolContext
        let sourceLocalMesh: Euclid.Mesh
        let pivot: SIMD3<Double>
        let worldMesh: Euclid.Mesh
        let worldFace: FaceTopology.PlanarFace
    }
    var faceRotateSession: FaceRotateSession?
    var faceRotateLastAngle: Double = 0
    var faceRotateLastAxis = SIMD3<Double>(0, 0, 1)
    var faceRotatePreviewRevision: UInt64 = 0

    // MARK: - Rotation orbit + exact angle (spec §5.3)

    /// The dashed circle drawn around the body while you rotate, plus
    /// the solid arc of how far it has swung. Live during a ring drag, and
    /// also up while an exact angle is being typed.
    struct RotationOrbit: Equatable {
        /// Which ring — its axis is the rotation axis and its basis the plane
        /// the circle is drawn in.
        var part: GizmoPart
        /// Where the drag was grabbed, radians in the ring's basis. The arc is
        /// swept from here, so it starts under the finger.
        var startAngle: Double
        /// Signed degrees swept so far.
        var degrees: Double
        /// True while the angle field is open instead of a drag being in flight.
        var isEditing: Bool
    }

    var rotationOrbit: RotationOrbit?

    /// Ring tapped (not dragged) → type an exact angle, the rotate twin of
    /// `axisEntryPart`.
    var angleEntryPart: GizmoPart?

    /// World radius of the orbit circle: outside the selection, so the circle
    /// rings the BODY rather than cutting through it (it is drawn that
    /// way). Falls back to the gizmo's own size when nothing has bounds.
    var rotationOrbitRadius: Double {
        guard let origin = gizmoOrigin else { return 0 }
        let pivot = SIMD3<Double>(Double(origin.x), Double(origin.y), Double(origin.z))
        var radius: Double = 0
        for id in selection {
            guard let body = session.document.body(with: id) else { continue }
            let bounds = Self.worldBounds(of: body)
            for i in 0..<8 {
                let corner = SIMD3<Double>(
                    (i & 1) == 0 ? bounds.min.x : bounds.max.x,
                    (i & 2) == 0 ? bounds.min.y : bounds.max.y,
                    (i & 4) == 0 ? bounds.min.z : bounds.max.z)
                radius = max(radius, simd_length(corner - pivot))
            }
        }
        for (sketch, ids) in modelSketchSelection {
            for entity in sketch.entities where ids.contains(entity.id) {
                for (_, point) in SketchHitTester.controlPoints(of: entity) {
                    radius = max(radius, simd_length(sketch.plane.toWorld(point) - pivot))
                }
            }
        }
        let gizmoWorld = Double(cameraControl?.gizmoWorldScale(at: origin) ?? 1)
        return max(radius * 1.08, gizmoWorld * 1.35)
    }

    /// The pill riding the orbit: the live swept angle, or an empty editable
    /// field once a ring has been tapped.
    struct RotationAngleLabel: Equatable {
        var part: GizmoPart
        var text: String
        var isEditable: Bool
    }

    var rotationAngleLabel: RotationAngleLabel? {
        guard let orbit = rotationOrbit else { return nil }
        if orbit.isEditing {
            return RotationAngleLabel(part: orbit.part, text: "", isEditable: true)
        }
        let rounded = (orbit.degrees * 10).rounded() / 10
        let text = rounded == rounded.rounded()
            ? String(format: "%.0f°", rounded)
            : String(format: "%.1f°", rounded)
        return RotationAngleLabel(part: orbit.part, text: text, isEditable: false)
    }

    // MARK: - Gizmo numeric entry (tap an arrow → exact axis distance)

    /// Arrow awaiting a typed distance (set by tapping, not dragging, a
    /// gizmo arrow; shows the distance field in NumericInputBar).
    var axisEntryPart: GizmoPart?

    /// The value pill riding the move gizmo: the live distance
    /// while a handle is dragged, or an empty editable field once an arrow has
    /// been TAPPED, so a move can be typed exactly instead of dragged.
    struct MoveDistanceLabel: Equatable {
        var part: GizmoPart
        var text: String
        /// True = show the text field (an arrow was tapped); false = a live
        /// read-out of the drag in flight.
        var isEditable: Bool
    }

    var moveDistanceLabel: MoveDistanceLabel? {
        guard gizmoOrigin != nil else { return nil }
        if let part = axisEntryPart {
            return MoveDistanceLabel(part: part, text: "", isEditable: true)
        }
        guard let delta = moveDragDelta, let part = gizmoHighlight, !part.isRing else {
            return nil
        }
        let d = SIMD3<Double>(Double(delta.x), Double(delta.y), Double(delta.z))
        let a = gizmoBasis.axis(part)
        // An arrow reads its own axis component (signed travel); a plane tile
        // reads how far the body slid in that plane.
        let distance = part.isArrow
            ? simd_dot(d, SIMD3<Double>(Double(a.x), Double(a.y), Double(a.z)))
            : simd_length(d)
        return MoveDistanceLabel(
            part: part,
            text: AppSettings.shared.unit.compactLengthString(fromMM: abs(distance)),
            isEditable: false)
    }

    // MARK: - Model-mode sketch Move/Rotate (QA-24)
    //
    // The Move/Rotate gizmo works for sketch edges selected in model
    // mode. With six edges (all of a sketch):
    // a distance typed on the up arrow moved the edges along it, the sketch
    // kept its identity and selection, History gained no step, an offset
    // plane built downstream re-evaluated (and failed), and Undo restored
    // everything. This is that path: a whole sketch moves as a rigid frame
    // (plane origin/axes; local geometry, constraints and dimensions are
    // untouched) and dependents rebuild in the same undo step. A subset of a
    // sketch moves within its plane through the constraint solver; taking a
    // subset off its plane is refused — native's behaviour for that case has
    // not been observed, and guessing at a sketch split would be worse than
    // saying so.

    /// Sketch entities selected while idle in model mode, by owning sketch.
    var modelSketchSelection: [(sketch: Sketch, ids: Set<UUID>)] {
        guard mode == .idle, selection.isEmpty, selectedImage == nil,
              !selectedSketchEntityIDs.isEmpty else { return [] }
        return session.document.sketches.compactMap { sketch in
            let ids = Set(sketch.entities.map(\.id)).intersection(selectedSketchEntityIDs)
            return ids.isEmpty ? nil : (sketch, ids)
        }
    }

    /// Sketch entities selected in model mode, including alongside bodies or planes.
    var selectedModelSketchEntities: [(sketch: Sketch, ids: Set<UUID>)] {
        guard mode.holdsMixedPick, selectedImage == nil,
              !selectedSketchEntityIDs.isEmpty else { return [] }
        return session.document.sketches.compactMap { sketch in
            let ids = Set(sketch.entities.map(\.id)).intersection(selectedSketchEntityIDs)
            return ids.isEmpty ? nil : (sketch, ids)
        }
    }

    /// True when the Move/Rotate gizmo is up for sketch entities in model mode.
    var hasModelSketchSelection: Bool { !modelSketchSelection.isEmpty }

    /// Where the gizmo attaches: the mean of the selected entities' anchors
    /// (line midpoint, rect centre, the centre of the circular kinds, the
    /// mean of a spline's points), in world.
    var modelSketchSelectionCentroid: SIMD3<Double>? {
        var sum = SIMD3<Double>.zero
        var count = 0
        for (sketch, ids) in modelSketchSelection {
            for entity in sketch.entities where ids.contains(entity.id) {
                sum += sketch.plane.toWorld(Self.entityAnchor(entity))
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : nil
    }

    /// A rigid motion in world: rotate about `pivot`, then translate.
    struct ModelSketchMotion {
        var translation: SIMD3<Double> = .zero
        var rotation = simd_quatd(ix: 0, iy: 0, iz: 0, r: 1)
        var pivot: SIMD3<Double>

        func apply(_ p: SIMD3<Double>) -> SIMD3<Double> {
            pivot + rotation.act(p - pivot) + translation
        }
        /// Moves nothing (a drag that snapped back to where it began).
        var isIdentity: Bool {
            simd_length(translation) < 1e-9 && simd_length(rotation.imag) < 1e-9
        }
        func applyDirection(_ d: SIMD3<Double>) -> SIMD3<Double> { rotation.act(d) }
    }

    enum ModelSketchTransformOutcome {
        /// `updated`: sketches whose frame or entities changed, by id.
        /// `added`: sketches split off for a subset taken off its plane —
        /// a new sketch is made for it (e.g. one edge
        /// moved along the normal becomes "Sketch 14").
        case sketches(updated: [SketchID: Sketch], added: [Sketch])
        case refused(String)
    }

    /// Copies keep one id per source for the whole drag, like split sketches.
    var modelSketchCopyIDs: [UUID: UUID] = [:]

    /// A split-off sketch keeps one identity and name for the whole drag, so
    /// the live preview and the committed result are the same sketch.
    var modelSketchSplitIdentities: [SketchID: (id: SketchID, name: String)] = [:] {
        didSet { if modelSketchSplitIdentities.isEmpty { modelSketchCopyIDs.removeAll() } }
    }

    struct ModelSketchMove {
        var baselines: [(sketch: Sketch, ids: Set<UUID>)]
        var pivot: SIMD3<Double>
        /// Copy badge was on when the drag began: add copies, keep originals.
        var copy = false
        var result: (updated: [SketchID: Sketch], added: [Sketch])?
        var title = L("Move")
        var noticeShown = false
    }
    var modelSketchMove: ModelSketchMove?

    // MARK: - Scale (uniform, about the body pivot — spec §5.4 v1)

    /// True while the palette's Scale tool shows its factor field.
    var scaleEntryActive = false {
        didSet {
            if !scaleEntryActive, scaleTool != nil {
                scaleTool = nil
                scaleDragState = nil
                scalePivotDragActive = false
                scalePreviewEntries.removeAll()
            }
        }
    }

    /// Factor typed in the scale bar; an empty-grid tap commits it
    /// (spec §5.4 "commit by tapping empty grid").
    var scalePendingFactor: Double = 1

    /// Copy badge on the scale bar (spec §5.4): committing scales a
    /// duplicate, keeping the original.
    var scaleCopyOnCommit = false

    /// Modern interactive Scale tool state, drag state, and live preview.
    var scaleTool: ScaleToolState?
    var scaleDragState: ScaleDragState?
    var scalePivotDragActive = false
    var scalePreviewEntries: [ScalePreviewEntry] = []
    var isCommittingScale = false
    @ObservationIgnored var scalePreviewRevision: UInt64 = 0

    // MARK: - Rotate Around Axis (plan §B6, spec §5.3)

    struct RotateAxisState {
        /// World axis line; nil until picked (sketch line or world-axis
        /// button).
        var axisPoint: SIMD3<Double>?
        var axisDirection: SIMD3<Double>?
        var angleDegrees: Double = 0
        /// Transforms when the tool opened (preview baseline + undo `before`).
        var before: [BodyID: Transform3D]
        /// Sketch entities rotated instead of (or besides) bodies: the
        /// sketches as they were when the tool opened, with the entity ids to
        /// move (Exit Sketch with an axis line and edges picked).
        var sketchBaselines: [(sketch: Sketch, ids: Set<UUID>)] = []
        /// The sketch line the axis was taken from (sketch-edge rotations),
        /// so re-picking a rotating line can swap it back into the moved set.
        var axisEntityID: UUID?
        /// Construction plane rotated instead of bodies.
        var planeBaseline: ConstructionPlane? = nil

        var hasAxis: Bool { axisPoint != nil && axisDirection != nil }
    }

    var rotateAxisState: RotateAxisState?
    /// Angle when the current scrub drag began (5°-snapped drags, spec §5.3).
    var rotateDragStartDegrees: Double = 0
    /// Interactive Rotate Around Axis state (bodies, faces, edges).
    var rotateAroundAxisState: RotateAroundAxisState? {
        didSet {
            handleRotateAroundAxisStateChange(from: oldValue)
        }
    }
    var rotateAroundAxisDrag: RevolveRingDrag?
    var rotateAroundAxisEditingAngle: Bool = false
    var rotateAroundAxisHandleStartDir: SIMD3<Double>?
    var rotateAroundAxisLastHandle: RevolveHandleState?
    var rotateAroundAxisDragStartPoint: CGPoint?
    var rotateAroundAxisDragTangent = CGVector(dx: 1, dy: 0)
    var rotateAroundAxisPreviewIDs: [BodyID: BodyID] = [:]
    var rotateAroundAxisPreviewEntries: [BodyID: RotateAroundAxisPreviewEntry] = [:]
    @ObservationIgnored var rotateAroundAxisPreviewJobs = PreviewJobQueue<RotateAroundAxisPreviewRequest>()
    @ObservationIgnored var rotateAroundAxisPreviewGen: UInt64 = 0
    @ObservationIgnored var rotateAroundAxisPreviewRevision: UInt64 = 0

    // MARK: - Translate (spec §5.2) & Align (spec §5.5 v1)

    /// Source point picked so far for Align (marker + pill state).
    var transformPickPoints: [SIMD3<Double>] = []
    /// Interactive Translate tool state, revealed face hints, and dot caches.
    var translateTool: TranslateToolState?
    var translateFaceHost: ConstructionPointHost?
    var translateRevealedFace: ConstructionPointHost?
    var translatePreviewIDs: [BodyID: BodyID] = [:]
    @ObservationIgnored var translateFlatFaceCenterCache: [BodyID: (revision: UInt64, transform: Transform3D, points: [SIMD3<Double>])] = [:]
    @ObservationIgnored var translateBodyDotsCache: [BodyID: (revision: UInt64, transform: Transform3D, points: [SIMD3<Double>])] = [:]
    /// True while point-to-point Translate is armed alongside face move arrows.
    var isFaceTranslateActive: Bool {
        if case .faceSelected = mode, faceMoveActive, translateTool?.isFaceTarget == true {
            return true
        }
        return false
    }
    /// Construction plane currently being moved/rotated with the gizmo.
    var planeMoveBefore: ConstructionPlane?
    /// Construction plane being translated by point-to-point picks.
    var translatePlaneID: ConstructionPlaneID? { translateTool?.planeID }
    /// Construction plane waiting for a mirror plane pick.
    var mirrorPlaneTargetID: ConstructionPlaneID?
    /// Construction plane pre-seeding Replace Face's target plane.
    var replaceSeedTargetPlane: SketchPlane?
    /// Body that moves in an Align (owner of the first tapped snap point).
    var alignSourceBody: BodyID?

    /// Sketch entities picked in model mode that Transform ▸ Move / Rotate can
    /// act on: the gizmo is up, or a sketch rotation is open on them.
    var canTransformModelSketches: Bool {
        hasModelSketchSelection || rotateAxisState?.sketchBaselines.isEmpty == false
    }

    /// Rotate Around Axis is open on sketch entities (the Copy badge applies).
    var isRotatingModelSketches: Bool { rotateAxisState?.sketchBaselines.isEmpty == false }

    /// True while the Move tool is armed (face-shear gizmo or body translate).
    var isMoveToolActive: Bool {
        if faceMoveActive { return true }
        if modelSketchMoveToolArmed, hasModelSketchSelection { return true }
        if case .translating = mode { return true }
        return false
    }

    /// True while the Scale tool is armed (face-taper gizmo or body scale entry).
    var isScaleToolActive: Bool { faceScaleActive || scaleEntryActive }

    /// True while the Rotate tool is armed (face-rotate rings or axis rotate).
    var isRotateToolActive: Bool {
        if faceRotateActive || isRotateAroundAxisOpen { return true }
        if case .rotatingAroundAxis = mode { return true }
        return false
    }

    // MARK: - Mirror (spec §5.6, Keep Original always on for v1)

    /// Mirror planes offered by the palette: world planes plus any
    /// construction planes in the document.
    var mirrorPlaneOptions: [(label: String, plane: SketchPlane)] {
        var options: [(label: String, plane: SketchPlane)] = [
            (L("XY Plane"), .worldXY),
            (L("YZ Plane"), .worldYZ),
            (L("ZX Plane"), .worldZX),
        ]
        for (index, plane) in session.document.planes.enumerated() {
            options.append((L("Plane \(index + 1)"), plane.plane))
        }
        return options
    }

    /// Mirror ▸ Keep Originals (spec §5.6). Off moves the bodies to the other
    /// side of the plane instead of adding mirrored copies.
    var mirrorKeepsOriginals = true

    /// The bodies a "Pick a Face or Plane…" mirror will reflect, held while
    /// the plane is being picked (the pick tap must not reselect them).
    var mirrorTargets: Set<BodyID> = []

    /// Mirror is waiting for a pick — what to mirror, or the plane.
    var isMirrorPickActive: Bool {
        switch mode {
        case .pickingMirrorSource, .pickingMirrorPlane: return true
        default: return false
        }
    }

    /// The status pill while Section View waits for its plane. (Mirror uses
    /// the modern top `ToolPill` instead.)
    var planePickPrompt: (icon: String, text: String)? {
        switch mode {
        case .pickingSectionPlane:
            return ("square.split.diagonal.2x2", "Choose a section plane")
        default:
            return nil
        }
    }

    // MARK: - Split Body (plan §B3, spec §4.9 v1: one plane or profile cutter)

    // MARK: - Chamfer / Fillet (Phase E, spec §4.3)

    /// The body whose edges the current blend picks are on (a blend is
    /// single-body v1). Cleared when the pick starts fresh on a new body.
    var blendBodyID: BodyID?
    /// Convex edges (body-LOCAL space) the user has toggled for the blend.
    var blendSelectedEdges: [SelectableEdge] = [] {
        didSet {
            // The arrow goes with the last edge, and its text field too (as
            // for Shell's faces below).
            if blendSelectedEdges.isEmpty, editingExtrudeArrow, case .pickingBlendEdges = mode {
                editingExtrudeArrow = false
            }
        }
    }
    var blendSelectionBRepID: ObjectIdentifier?
    /// The picked edges as a person counts them: a hole rim is one edge,
    /// however many segments its mesh splits it into.
    var blendSelectedEdgeCount: Int { EdgeTopology.distinctEdgeCount(blendSelectedEdges) }
    /// The blend size (setback for chamfer, radius for fillet), in mm.
    var blendValue: Double = 1 {
        didSet {
            guard !suppressBlendPreviewUpdate, blendValue != oldValue else { return }
            if isComputingBlendCommit {
                suppressBlendPreviewUpdate = true
                blendValue = oldValue
                suppressBlendPreviewUpdate = false
                return
            }
            updateBlendPreview()
        }
    }
    /// Live result preview: the source body with the pending blend applied,
    /// rendered IN PLACE of the source while the pick is armed (same swap the
    /// face push/pull preview uses). Monotonic revision keeps the GPU cache
    /// fresh across recomputes.
    var blendPreview: Body? {
        didSet {
            if blendPreview == nil {
                blendLastBuilt = nil
                blendPreviewSourceRevision = nil
            }
        }
    }
    var blendPreviewRevision: UInt64 = 0
    /// Blend previews' own mesh-revision range (bits 62 and 61 together):
    /// `DocumentSession.scratchRevisionBase` is bit 62 alone and its
    /// revisions never reach bit 61, Shell uses bit 61 alone, and bits
    /// 50-60 and 63 belong to other previews. A preview sharing a document
    /// body's id AND revision would leave the GPU cache drawing the old mesh.
    nonisolated static let blendPreviewRevisionBase: UInt64 = 3 << 61
    /// The size drag is past the largest size the kernel builds: the arrow
    /// is red and keeps following the finger, no preview is built and the
    /// part shows as it was before the modification.
    var blendDragPastLimit = false
    /// What a release while red goes back to: the kind, size and preview
    /// this drag started from (captured in `beginBlendDrag`).
    struct BlendDragRestore {
        let kind: BlendKind
        let value: Double
        /// Nil when the shown preview was not trustworthy: rebuilt on restore.
        let preview: Body?
        let lastBuilt: (kind: BlendKind, value: Double)?
        let sourceRevision: UInt64?
        let failure: String?
    }
    var blendDragRestore: BlendDragRestore?
    /// The kind and size this drag began at, when the release before it was
    /// still settling: not known to build yet, so going back to it rebuilds
    /// it, with `blendDragRestore` (the last good state) behind it.
    var blendDragUnconfirmedStart: (kind: BlendKind, value: Double)?
    /// A release whose size grid snapping rounded UP while the largest size
    /// was still being computed: that maximum decides where it settles.
    /// `refused`: the rounded size did not build, so the settle waits for it.
    struct BlendDragRoundedRelease {
        let kind: BlendKind
        /// The size under the finger, before snapping.
        let raw: Double
        var refused = false
    }
    var blendDragRoundedRelease: BlendDragRoundedRelease?
    /// The size under the finger at the drag's latest move, before snapping.
    var blendDragLastRaw: Double?
    /// Kinds whose largest size is still being computed for this drag.
    var blendDragCapPending: Set<BlendKind> = []
    /// The drag's latest delta, to re-evaluate when its cap lands after
    /// the finger stopped moving.
    var blendDragLastDelta: Double?
    /// The smallest size of each kind the kernel finally refused in this
    /// drag: the limit when no cap is known.
    var blendDragRefused: [BlendKind: Double] = [:]
    var blendLastBuilt: (kind: BlendKind, value: Double)?
    var blendPreviewSourceRevision: UInt64?
    var blendPreviewRefused: (kind: BlendKind, value: Double, edgeKey: [SIMD3<Float>],
                                      sourceRevision: UInt64, message: String)?
    var suppressBlendPreviewUpdate = false
    var blendDragCapGeneration: UInt64 = 0

    /// An edge picked straight off the body (not from Tools or History):
    /// the arrow's drag sets a SIGNED size — toward the body a chamfer, away
    /// a fillet — and crossing zero switches between them, for as long as
    /// the pick lasts (as the reference modeller does on screen). Typing a
    /// size keeps whichever kind is showing (fillet to start with).
    var blendKindOpen = false
    /// The signed size at the start of the current drag (see
    /// `blendSignedSize`), for a pick whose kind is open.
    var blendDragSignedStart: Double = 0
    /// Each kind's ceiling for this drag, worked out the first time the
    /// drag reaches that side (a value of nil: the kernel found none).
    var blendDragCaps: [BlendKind: Double?] = [:]
    /// Draws the shape as it was before this blend edit, translucent, under
    /// the preview; an id of its own so the GPU cache never swaps the real
    /// body's buffers back and forth.
    private let blendGhostID = BodyID()
    /// The faded "before" body under a face push/pull preview.
    private let facePullGhostID = BodyID()
    /// The approximate drag-preview prism drawable ID (distinct from `facePullGhostID`).
    private let approxFacePreviewID = BodyID()
    /// The approximate drag-preview blend strip drawable ID (distinct from `blendGhostID`).
    let approxBlendPreviewID = BodyID()

    /// The feature being re-edited, when the pick was entered from a History
    /// row rather than from the Modify palette. Nil for a fresh blend.
    var blendEditingFeature: FeatureID?

    /// The body reference the edited feature already names.
    ///
    /// Kept rather than rebuilt at commit time: its `producer` is the UPSTREAM
    /// feature that made the body, not the blend itself. Reconstructing it from
    /// the blend's own id yields a self-referential ref that cannot resolve.
    var blendEditBodyRef: BodyRef?

    /// The PRE-blend body, held for the duration of an edit.
    ///
    /// A blend replaces its body in place, so the document's copy already has
    /// the blend on it; previewing and committing against that would blend the
    /// result a second time. Recovered once, when the edit begins.
    var blendEditSource: Body?

    /// The body the current pick blends: the pre-blend one while editing an
    /// existing feature, otherwise the document's own.
    var blendSource: Body? {
        if let editSource = blendEditSource { return editSource }
        guard let id = blendBodyID else { return nil }
        return session.document.body(with: id)
    }

    /// A blend preview's inputs, snapshotted on the main actor so the
    /// kernel call can run anywhere (`buildBlend`).
    nonisolated struct BlendPreviewInputs: Sendable {
        let kind: BlendKind
        let isFillet: Bool
        let value: Double
        let source: Body
        /// OCCT: the picked edges' midpoints. Nil: the mesh blend, on `specs`.
        let midpoints: [SIMD3<Double>]?
        /// OCCT: deduplicated 1-based kernel edge-map indices when all picked
        /// segments carry a `kernelEdge`; nil falls back to `midpoints`.
        var edgeIndices: [Int]? = nil
        let specs: [BlendEdgeSpec]
        /// What the bar says when the mesh blend refuses.
        let meshRefusal: String
        /// The picked edges' midpoints when requested: a result for an edge
        /// set since changed (a toggle mid-drag) is dropped.
        var edgeKey: [SIMD3<Float>] = []
        /// Skip post-op `BRepCheck_Analyzer` / `ShapeFix` during live drags;
        /// release settle and commit validate before replacing the body.
        var skipValidation: Bool = false
    }

    #if DEBUG
    /// Test hook: counts blend kernel builds, preview copies, main-thread cap
    /// queries, and in-flight preview jobs.
    nonisolated enum BlendPreviewDebug {
        private static let state = OSAllocatedUnfairLock(initialState: (all: 0, main: 0))
        private static let copies = OSAllocatedUnfairLock(initialState: 0)
        private static let mainCaps = OSAllocatedUnfairLock(initialState: 0)
        private static let inFlight = OSAllocatedUnfairLock(initialState: 0)
        static var counts: (all: Int, main: Int) { state.withLock { $0 } }
        static var previewCopies: Int { copies.withLock { $0 } }
        static var capQueriesOnMain: Int { mainCaps.withLock { $0 } }
        static var previewJobsInFlight: Int { inFlight.withLock { $0 } }
        nonisolated(unsafe) static var previewBuildDelay: Double = 0
        nonisolated(unsafe) static var commitBuildDelay: Double = 0
        nonisolated(unsafe) static var capDelay: Double = 0
        static func record() {
            let onMain = Thread.isMainThread
            state.withLock { $0.all += 1; if onMain { $0.main += 1 } }
        }
        static func recordPreviewCopy() { copies.withLock { $0 += 1 } }
        static func recordCapQueryOnMain() { mainCaps.withLock { $0 += 1 } }
        static func previewJobBegan() { inFlight.withLock { $0 += 1 } }
        static func previewJobEnded() { inFlight.withLock { $0 -= 1 } }
        static func reset() {
            state.withLock { $0 = (0, 0) }
            copies.withLock { $0 = 0 }
            mainCaps.withLock { $0 = 0 }
            previewBuildDelay = 0
            commitBuildDelay = 0
            capDelay = 0
        }
    }
    #endif

    /// The blend's kernel call and the mesh of its result — off the main
    /// actor during a drag, under `PreviewKernelGate` either way. `failure`
    /// is the bar's reason when `body` is nil. A background job passes its
    /// `ticket`: revoked before the kernel was reached, it builds nothing.
    nonisolated static func buildBlend(_ inputs: BlendPreviewInputs, revision: UInt64,
                                       ticket: PreviewKernelGate.Ticket? = nil,
                                       sourceCopy: FacePreviewSourceCopy? = nil)
        -> (body: Body?, failure: String?) {
        let built = buildBlendResult(inputs, revision: revision, ticket: ticket,
                                     sourceCopy: sourceCopy)
        return (built.body, built.failure)
    }

    nonisolated static func buildBlendResult(
        _ inputs: BlendPreviewInputs, revision: UInt64,
        ticket: PreviewKernelGate.Ticket? = nil,
        privateCopy: Bool = false,
        sourceCopy: FacePreviewSourceCopy? = nil,
        cancelToken: OCCTCancelToken? = nil
    ) -> (body: Body?, failure: String?, isFinal: Bool) {
        let source = inputs.source
        #if DEBUG
        let isPreviewJob = sourceCopy != nil
        if isPreviewJob { BlendPreviewDebug.previewJobBegan() }
        defer { if isPreviewJob { BlendPreviewDebug.previewJobEnded() } }
        #endif
        guard let midpoints = inputs.midpoints, let liveBrep = source.brep else {
            let mesh = KernelOps.blendEdges(
                mesh: source.euclidMesh(), edges: inputs.specs,
                amount: inputs.value, isFillet: inputs.isFillet)
            // The mesh blend refuses (empty) rather than ship a broken solid:
            // a size past the rim's curvature, or a result with holes in it.
            guard !mesh.polygons.isEmpty else { return (nil, inputs.meshRefusal, true) }
            return (Body(id: source.id, name: source.name, transform: source.transform,
                         primitive: nil, euclidMesh: mesh, revision: revision), nil, false)
        }
        var brep = liveBrep
        if privateCopy {
            #if DEBUG
            BlendPreviewDebug.record()
            #endif
            guard let copy = PreviewKernelGate.run(ticket, { OCCTKernel.deepCopy(liveBrep) }) ?? nil else {
                return (nil, L("the body could not be copied for the blend"), false)
            }
            brep = copy
            #if DEBUG
            if BlendPreviewDebug.commitBuildDelay > 0 {
                Thread.sleep(forTimeInterval: BlendPreviewDebug.commitBuildDelay)
            }
            #endif
        }
        var onCopy = privateCopy
        if let cache = sourceCopy, !privateCopy, let ticket {
            let cached = cache.copy(of: liveBrep) {
                guard let made = PreviewKernelGate.run(ticket, { () -> BRepHandle? in
                    #if DEBUG
                    BlendPreviewDebug.recordPreviewCopy()
                    #endif
                    return OCCTKernel.deepCopy(liveBrep)
                }) else { return .failure(.superseded) }
                guard let made else {
                    return .failure(.kernelRefused(L("the body could not be copied for the blend")))
                }
                return .success(made)
            }
            let copy: BRepHandle
            switch cached {
            case let .success(value): copy = value
            case let .failure(error):
                return (nil, error == .superseded ? nil : error.message, error.isFinal)
            }
            guard PreviewKernelGate.isCurrent(ticket) else {
                return (nil, nil, false)
            }
            #if DEBUG
            if BlendPreviewDebug.previewBuildDelay > 0 {
                Thread.sleep(forTimeInterval: BlendPreviewDebug.previewBuildDelay)
            }
            #endif
            brep = copy
            onCopy = true
        }
        let compute = { () -> (body: Body?, failure: String?, isFinal: Bool) in
            #if DEBUG
            if !privateCopy { BlendPreviewDebug.record() }
            #endif
            let runKernel = { () -> Result<BRepHandle, OCCTOpError> in
                if let cache = sourceCopy, !privateCopy, onCopy {
                    let planResult: Result<OCCTKernel.BlendPlan, OCCTOpError>
                    if let edgeIndices = inputs.edgeIndices {
                        planResult = cache.blendPlan(for: liveBrep, edgeIndices: edgeIndices, points: []) {
                            OCCTKernel.prepareBlendPlan(brep, edgeIndices: edgeIndices)
                        }
                    } else {
                        let tolerance = OCCTKernel.matchTolerance(for: brep)
                        planResult = cache.blendPlan(for: liveBrep, edgeIndices: nil, points: midpoints) {
                            OCCTKernel.prepareBlendPlan(brep, at: midpoints, tolerance: tolerance)
                        }
                    }
                    switch planResult {
                    case let .failure(error):
                        return .failure(error)
                    case let .success(plan):
                        return OCCTKernel.blendResult(with: plan, amount: inputs.value, isFillet: inputs.isFillet)
                    }
                }
                if let edgeIndices = inputs.edgeIndices {
                    return inputs.isFillet
                        ? OCCTKernel.filletResult(brep, edgeIndices: edgeIndices, radius: inputs.value)
                        : OCCTKernel.chamferResult(brep, edgeIndices: edgeIndices, distance: inputs.value)
                } else {
                    // Deflection-derived, not body-size-derived — same rule as replay
                    // (FeatureGraph.evalEdgeBlend, docs/FREECAD_PLAYBOOK.md T1).
                    let tolerance = OCCTKernel.matchTolerance(for: brep)
                    return inputs.isFillet
                        ? OCCTKernel.filletResult(brep, at: midpoints, radius: inputs.value,
                                                  tolerance: tolerance)
                        : OCCTKernel.chamferResult(brep, at: midpoints, distance: inputs.value,
                                                   tolerance: tolerance)
                }
            }
            let blended = OCCTKernel.withCancelToken(cancelToken ?? ticket?.cancelToken) {
                inputs.skipValidation
                    ? OCCTKernel.withPreviewValidationSkipped(runKernel)
                    : runKernel()
            }
            switch blended {
            case let .failure(error):
                return (nil, error.message, error.isFinal)
            case let .success(handle):
                // No Euclid copy per drag frame (it was ~250 ms on a 15k-triangle
                // body, twice: the source's and the result's); the Euclid
                // mirror stays lazy on demand via `euclidMesh()`.
                var result = Body(
                    id: source.id, name: source.name, transform: source.transform,
                    primitive: nil, euclidMesh: Euclid.Mesh([]), revision: revision)
                guard result.adoptBRep(handle) else {
                    return (nil, L("the blended solid could not be meshed"), true)
                }
                return (result, nil, false)
            }
        }
        if onCopy { return compute() }
        return PreviewKernelGate.run(ticket, compute) ?? (nil, nil, false)
    }

    struct BlendSessionInput: Equatable {
        let kind: BlendKind
        let value: Double
        let edgeKey: [SIMD3<Float>]
    }

    /// From `beginBlendDrag` until its release has settled: a refusal
    /// turns the arrow red (`blendDragPastLimit`).
    var isDraggingBlendSize = false
    /// A size drag is on: its previews run in the background, latest wins
    /// (`blendPreviewJobs`). Cleared first at the drag's end, which settles
    /// the size in the background.
    var blendDragInBackground = false
    var blendPreviewJobs = PreviewJobQueue<BlendPreviewInputs>()
    var blendPreviewSourceCopy = FacePreviewSourceCopy()
    var blendPreviewSession = ToolPreviewSession<BlendSessionInput>()
    var blendLatestRequestSkippedValidation = false
    /// Cached per-drag edge frames for `ApproximatePreview.blendStrip`.
    var approxBlendEdges: [ApproximatePreview.BlendEdge]? {
        didSet { if approxBlendEdges == nil { approxBlendSourceCache = ApproximateResult.SourceCache() } }
    }
    /// The drag's mesh-result jobs (latest wins, one running, off the main
    /// actor) and the source body's Euclid mesh they share.
    var approxBlendResultJobs = PreviewJobQueue<ApproximateResult.Request>()
    var approxBlendSourceCache = ApproximateResult.SourceCache()
    var approxBlendResultRevision: UInt64 = 0
    /// The newest landed mesh result of the approximate blend drag
    /// (body-local); what the scene draws. `value` is the size it was built for.
    internal(set) var approximateBlendResult: (mesh: RenderMesh, edges: FeatureEdgeSet, value: Double, revision: UInt64)?
    /// Monotonic revision for the approximate blend drawable in `GPUResourceCache`.
    var approxBlendRevision: UInt64 = 0
    /// Current approximate blend drag preview (kept separate from `blendPreview`
    /// so commit reuse never mistakes it for an exact B-rep result).
    internal(set) var approximateBlendPreview: (mesh: RenderMesh, kind: BlendKind, value: Double, isAdditive: Bool, revision: UInt64, edges: FeatureEdgeSet?)?
    /// Generation counter cancelling superseded blend pause-debounce tasks.
    var approxBlendPauseGeneration: UInt64 = 0
    /// This size drag found the exact preview too slow (a job took longer
    /// than `exactBlendDragBudget`): it falls back to the approximate mesh per
    /// tick with the exact preview on pause. Reset per drag.
    var blendDragExactTooSlow = false
    /// This size drag has shown an exact preview, so the approximate stopgap
    /// is no longer built per tick (fast mode). Reset per drag.
    var blendDragShownExact = false
    #if DEBUG
    /// Longest an exact blend preview job may take before a size drag falls
    /// back to the approximate mesh preview for the rest of the drag.
    static var exactBlendDragBudget: TimeInterval = 0.12
    #else
    static let exactBlendDragBudget: TimeInterval = 0.12
    #endif
    var isSettlingBlendDrag: Bool { blendPreviewSession.isSettlingDrag }
    var isComputingBlendCommit: Bool { blendPreviewSession.isComputingCommit }

    /// How far an approximate slab is padded off the source body's faces
    /// (body-local mm), from the size of the face or edges it starts on (never
    /// the drag length, which would widen the pocket): far above depth
    /// precision at working distances, far below anything the eye resolves.
    nonisolated static func approxSlabPad(extent: Float) -> Float {
        guard extent.isFinite else { return 0 }
        return min(max(2e-3 * extent, 1e-4), 0.25)
    }

    /// Why the current blend preview failed to build, in user terms — the
    /// typed diagnostic from OCCT ("2 of 6 edges can't take this size…"),
    /// shown in the blend bar. Nil while the preview is valid or nothing is
    /// picked yet. Set by `blendedBody`.
    var blendPreviewFailure: String?

    /// Whether the blend can be committed (edges picked on one body, a positive
    /// size, and the result is non-empty — a too-big blend that ate the body
    /// keeps Apply disabled, mirroring the red arrow).
    var canCommitBlend: Bool {
        if case .pickingBlendEdges = mode {
            // Reopened at zero: applying removes the blend.
            if blendEditingFeature != nil, blendValue <= 1e-6 { return true }
            return !blendSelectedEdges.isEmpty && blendValue > 1e-6
                && blendPreview != nil && !blendDragPastLimit
                && blendDragRoundedRelease?.refused != true
        }
        return false
    }

    /// Drag-to-size: value at drag start; the drag applies a delta to it.
    var blendDragStartValue: Double?
    /// Kernel-derived ceiling for the current fillet drag, in mm — bisection
    /// over real checked builds (docs/FREECAD_PLAYBOOK.md F3), so the red
    /// arrow past it and Apply agree by construction. Nil for chamfers, mesh-path bodies,
    /// or when the probe found nothing blendable; the typed preview errors
    /// still cover those. Shown in the blend bar while dragging.
    var blendDragMax: Double?

    /// An open pick's kind and size for signed size `signed` (start of
    /// drag plus the drag's travel along the arrow, which points into the
    /// body): positive is a chamfer of that setback, negative a fillet of
    /// that radius, zero neither (`kind` nil: keep what is showing).
    nonisolated static func blendSignedSize(_ signed: Double) -> (kind: BlendKind?, value: Double) {
        if signed > 0 { return (.chamfer, signed) }
        if signed < 0 { return (.fillet, -signed) }
        return (nil, 0)
    }

    /// Screen distance (points) a tap must keep from every edge to count as a
    /// tap on the face rather than on the nearest edge.
    static let blendFaceTapClearancePoints: CGFloat = 18

    // MARK: - Shell (Phase E, spec §4.4)

    /// The body the current shell pick hollows (single-body, like blends).
    var shellBodyID: BodyID?
    /// Planar faces (body-LOCAL space) the user has toggled OPEN. Empty is
    /// valid: whole-body Shell yields an enclosed hollow.
    var shellSelectedFaces: [PlanarFace] = [] {
        didSet {
            // Per-tick caches key on this generation, never on the faces'
            // triangle sets (a tick must not scale with the face size).
            shellFacesGeneration &+= 1
            shellOpenPointsCache = nil
            shellArrowAnchorCache = nil
            // Close the arrow's text field when switching between closed and
            // open-face anchors, because the arrow jumps in both directions.
            if oldValue.isEmpty != shellSelectedFaces.isEmpty, editingExtrudeArrow,
               case .pickingShellFaces = mode {
                editingExtrudeArrow = false
            }
        }
    }
    /// Bumped whenever the open faces change; what staleness checks compare.
    var shellFacesGeneration: UInt64 = 0
    @ObservationIgnored var shellOpenPointsCache: (sourceRevision: UInt64, generation: UInt64, points: [SIMD3<Double>])?
    @ObservationIgnored var shellArrowAnchorCache: (bodyID: BodyID, meshRevision: UInt64, generation: UInt64, anchor: ShellArrowAnchor.Anchor?)?
    /// Editing an existing shell node (History "Edit Faces"): the node, its
    /// consumed-body ref, and the replayed INPUT body the pick and preview
    /// run against — the document's copy is already hollow.
    var shellEditingFeature: FeatureID?
    var shellEditBodyRef: BodyRef?
    var shellEditSource: Body?
    /// A Move, Mirror or Pattern step reopened from History in its tool
    /// (`EditorViewModel+BodyStepEdit`).
    var bodyStepEdit: BodyStepEdit?
    /// The reopened Move step's original placement, drawn faint.
    let bodyStepGhostID = BodyID()
    /// The reopened Mirror step's live result.
    let mirrorStepPreviewID = BodyID()
    @ObservationIgnored var mirrorStepPreviewRevision: UInt64 = 0
    /// Interactive Mirror tool state and live preview entries.
    var armedMirrorTool: MirrorToolState? {
        didSet { syncLockedOriginTileSide() }
    }
    var mirrorPreviewEntries: [MirrorPreviewEntry] = []
    @ObservationIgnored var mirrorPreviewGeneration: UInt64 = 0
    /// The body the shell pick previews from: the replayed input while
    /// editing, else the live document body.
    var shellSourceBody: Body? {
        if let source = shellEditSource { return source }
        return shellBodyID.flatMap { session.document.body(with: $0) }
    }
    /// Wall thickness in mm, SIGNED: positive hollows inward, negative grows
    /// the wall outward, zero is nothing to do (no preview, can't commit).
    var shellThickness: Double = 2 {
        didSet {
            guard !suppressShellPreviewUpdate, shellThickness != oldValue else { return }
            if isComputingShellCommit {
                suppressShellPreviewUpdate = true
                shellThickness = oldValue
                suppressShellPreviewUpdate = false
                return
            }
            updateShellPreview()
        }
    }
    /// How the wall meets itself at the body's edges. Recorded explicitly on
    /// every commit; a new shell starts sharp.
    var shellCorner: ShellCorner = .sharp {
        didSet {
            guard !suppressShellPreviewUpdate, shellCorner != oldValue else { return }
            if isComputingShellCommit {
                suppressShellPreviewUpdate = true
                shellCorner = oldValue
                suppressShellPreviewUpdate = false
                return
            }
            updateShellPreview()
        }
    }
    /// The thickness when the on-canvas arrow drag began; nil when not
    /// dragging. While set, the open faces' blue fill is hidden.
    var shellDragStartThickness: Double?
    var shellDragActive: Bool { shellDragStartThickness != nil }
    /// From drag begin until the release has settled (the blend's
    /// `isDraggingBlendSize`): exact builds skip validation and a refusal
    /// holds the last good preview.
    var isDraggingShellThickness = false
    /// This drag found the exact build slower than `exactShellDragBudget`:
    /// the rest of it shows the mesh per tick, exact on pause or release.
    var shellDragExactTooSlow = false
    /// This drag has shown an exact result for the current sign: the mesh
    /// stopgap is no longer built per tick (fast mode).
    var shellDragShownExact = false
    /// A drag past what builds: `shellPreview` stays at the last thickness
    /// that built (`shellLastBuilt`) and the arrow turns red.
    var shellPreviewHeld = false
    /// Trustworthy state captured at `beginShellDrag()`, restored when a drag
    /// is released while red (matching Chamfer/Fillet).
    struct ShellDragRestore {
        let thickness: Double
        let preview: Body?
        let lastBuilt: ShellSessionInput?
        let sourceRevision: UInt64?
    }
    /// Lowest refused |thickness| per sign (`thickness > 0`) observed during
    /// the active drag: once a side refuses, dragging further on that side
    /// stays red without re-querying the kernel (prevents resurrection past
    /// a dead zone, e.g. 81.1 mm after 71.15 mm).
    var shellDragRefused: [Bool: Double] = [:]
    /// True while the current drag thickness is at or past `shellDragRefused`
    /// on its side (or held after a refusal).
    var shellDragPastLimit = false
    /// The state captured when the current drag began, restored if the user
    /// releases while the arrow is red (matching Chamfer/Fillet).
    var shellDragRestore: ShellDragRestore?
    /// Identity of a cached inward shell cap (fast curvature estimate or
    /// exact background OCCT bisection).
    struct ShellCapKey: Equatable, Sendable {
        let bodyID: BodyID
        let sourceRevision: UInt64
        let facesGeneration: UInt64
        let corner: ShellCorner
    }
    struct ShellInwardCap: Equatable, Sendable {
        let key: ShellCapKey
        let value: Double
        let isExact: Bool
    }
    var shellInwardCap: ShellInwardCap?
    var shellInwardCapPending: ShellCapKey?
    var shellInwardCapExhausted: ShellCapKey?
    var shellInwardCapGeneration: UInt64 = 0
    var shellInwardCapCancelToken: OCCTCancelToken?
    #if DEBUG
    static var shellCapSearchEnabled = true
    #endif
    var shellLatestRequestSkippedValidation = false
    #if DEBUG
    static var exactShellDragBudget: TimeInterval = 0.12
    #else
    static let exactShellDragBudget: TimeInterval = 0.12
    #endif

    /// What an `ApproximateShell` plan was built for.
    struct ShellPlanKey: Equatable, Sendable {
        let bodyID: BodyID
        let sourceRevision: UInt64
        let facesGeneration: UInt64
        let round: Bool
    }
    /// The latest landed plan (nil plan: the body can't be approximated).
    var approxShellPlan: (key: ShellPlanKey, plan: ApproximateShell.Plan?)?
    /// The plan being prepared off-main, latest wins.
    var approxShellPlanPending: ShellPlanKey?
    var approxShellPlanGeneration: UInt64 = 0
    /// The cheap mesh shown in place of the source (body-local), kept apart
    /// from `shellPreview` so a commit can never take it for a result.
    internal(set) var approximateShellPreview: (mesh: RenderMesh, edges: FeatureEdgeSet, thickness: Double, revision: UInt64)?
    var approxShellRevision: UInt64 = 0
    var approxShellPauseGeneration: UInt64 = 0
    /// Live result preview, rendered in place of the source (same swap as the
    /// blend preview). Nil when the thickness eats the body — Apply disables.
    var shellPreview: Body? {
        didSet {
            if shellPreview == nil {
                shellLastBuilt = nil
                shellPreviewSourceRevision = nil
            }
        }
    }
    var shellPreviewRevision: UInt64 = 0
    var suppressShellPreviewUpdate = false

    nonisolated struct ShellPreviewInputs: Sendable {
        let source: Body
        let thickness: Double
        let corner: ShellCorner
        let openPoints: [SIMD3<Double>]
        let openFaces: [PlanarFace]
        /// The open faces' generation (`shellFacesGeneration`) when asked.
        var facesGeneration: UInt64 = 0
        /// A drag tick: build without BRepCheck (the result is not
        /// known-valid, so a commit validates it first).
        var skipValidation = false
    }

    struct ShellSessionInput: Equatable {
        let bodyID: BodyID
        let thickness: Double
        let corner: ShellCorner
        let facesGeneration: UInt64

        /// Same body, faces and corner, at any thickness.
        func sameShell(as other: ShellSessionInput) -> Bool {
            bodyID == other.bodyID && corner == other.corner
                && facesGeneration == other.facesGeneration
        }

        /// The same shell, at a thickness within float noise.
        func matches(_ other: ShellSessionInput) -> Bool {
            sameShell(as: other) && abs(thickness - other.thickness) < 1e-9
        }
    }

    #if DEBUG
    /// Test hook: counts shell kernel builds, preview copies, and in-flight
    /// preview jobs.
    nonisolated enum ShellPreviewDebug {
        private static let state = OSAllocatedUnfairLock(initialState: (all: 0, main: 0))
        private static let copies = OSAllocatedUnfairLock(initialState: 0)
        private static let inFlight = OSAllocatedUnfairLock(initialState: 0)
        static var counts: (all: Int, main: Int) { state.withLock { $0 } }
        static var previewCopies: Int { copies.withLock { $0 } }
        static var previewJobsInFlight: Int { inFlight.withLock { $0 } }
        nonisolated(unsafe) static var previewBuildDelay: Double = 0
        nonisolated(unsafe) static var commitBuildDelay: Double = 0
        static func record() {
            let onMain = Thread.isMainThread
            state.withLock { $0.all += 1; if onMain { $0.main += 1 } }
        }
        static func recordPreviewCopy() { copies.withLock { $0 += 1 } }
        static func previewJobBegan() { inFlight.withLock { $0 += 1 } }
        static func previewJobEnded() { inFlight.withLock { $0 -= 1 } }
        static func reset() {
            state.withLock { $0 = (0, 0) }
            copies.withLock { $0 = 0 }
            previewBuildDelay = 0
            commitBuildDelay = 0
        }
    }
    #endif

    var shellPreviewJobs = PreviewJobQueue<ShellPreviewInputs>()
    var shellPreviewSourceCopy = FacePreviewSourceCopy()
    var shellPreviewSession = ToolPreviewSession<ShellSessionInput>()
    var shellPreviewSourceRevision: UInt64?
    var shellLastBuilt: ShellSessionInput?
    var shellPreviewRefused: (input: ShellSessionInput, sourceRevision: UInt64, message: String)?

    var isComputingShellCommit: Bool { shellPreviewSession.isComputingCommit }
    var isSettlingShellPreview: Bool { !shellPreviewJobs.isIdle || shellPreviewSession.isSettlingDrag }

    /// The point each open face is handed to OCCT by: a point ON the face,
    /// from the same helper the evaluator uses, so the live preview and the
    /// feature it commits pick the same faces. It used to be the centroid of
    /// the face's outline, which is the OUTER boundary: on a face with a hole
    /// that centroid lands in the hole, OCCT refused the pick, and the preview
    /// stayed empty with Apply disabled on any holed face, while the same
    /// shell built fine over the bridge and on History replay (2026-09-16).
    nonisolated static func shellOpenPoints(
        for faces: [FaceTopology.PlanarFace], mesh: RenderMesh
    ) -> [SIMD3<Double>] {
        faces.map { FeatureGraph.pointOnPlanarFace($0, mesh: mesh) }
    }

    nonisolated static func buildShell(
        _ inputs: ShellPreviewInputs, revision: UInt64,
        ticket: PreviewKernelGate.Ticket? = nil,
        privateCopy: Bool = false,
        sourceCopy: FacePreviewSourceCopy? = nil,
        cancelToken: OCCTCancelToken? = nil
    ) -> (body: Body?, failure: String?, isFinal: Bool) {
        let source = inputs.source
        #if DEBUG
        let isPreviewJob = sourceCopy != nil
        if isPreviewJob { ShellPreviewDebug.previewJobBegan() }
        defer { if isPreviewJob { ShellPreviewDebug.previewJobEnded() } }
        #endif
        guard OCCTKernel.useOCCTAsSourceOfTruth, let liveBrep = source.brep else {
            // The mesh inset only hollows inward.
            guard inputs.thickness > 0 else {
                return (nil, L("This body has no exact geometry, so its wall can only go inward — use a positive thickness."), true)
            }
            let mesh = KernelOps.shell(
                mesh: source.euclidMesh(), thickness: inputs.thickness,
                openFaces: inputs.openFaces)
            guard !mesh.polygons.isEmpty else {
                return (nil, L("The shell produced no geometry — try a thinner wall."), true)
            }
            return (Body(id: source.id, name: source.name, transform: source.transform,
                         primitive: nil, euclidMesh: mesh, revision: revision), nil, false)
        }
        var brep = liveBrep
        if privateCopy {
            #if DEBUG
            ShellPreviewDebug.record()
            #endif
            guard let copy = PreviewKernelGate.run(ticket, { OCCTKernel.deepCopy(liveBrep) }) ?? nil else {
                return (nil, L("the body could not be copied for the shell"), false)
            }
            brep = copy
            #if DEBUG
            if ShellPreviewDebug.commitBuildDelay > 0 {
                Thread.sleep(forTimeInterval: ShellPreviewDebug.commitBuildDelay)
            }
            #endif
        }
        var onCopy = privateCopy
        if let cache = sourceCopy, !privateCopy, let ticket {
            let cached = cache.copy(of: liveBrep) {
                guard let made = PreviewKernelGate.run(ticket, { () -> BRepHandle? in
                    #if DEBUG
                    ShellPreviewDebug.recordPreviewCopy()
                    #endif
                    return OCCTKernel.deepCopy(liveBrep)
                }) else { return .failure(.superseded) }
                guard let made else {
                    return .failure(.kernelRefused(L("the body could not be copied for the shell")))
                }
                return .success(made)
            }
            let copy: BRepHandle
            switch cached {
            case let .success(value): copy = value
            case let .failure(error):
                return (nil, error == .superseded ? nil : error.message, error.isFinal)
            }
            guard PreviewKernelGate.isCurrent(ticket) else {
                return (nil, nil, false)
            }
            #if DEBUG
            if ShellPreviewDebug.previewBuildDelay > 0 {
                Thread.sleep(forTimeInterval: ShellPreviewDebug.previewBuildDelay)
            }
            #endif
            brep = copy
            onCopy = true
        }
        let compute = { () -> (body: Body?, failure: String?, isFinal: Bool) in
            #if DEBUG
            if !privateCopy { ShellPreviewDebug.record() }
            #endif
            let runKernel = { () -> Result<BRepHandle, OCCTOpError> in
                if let cache = sourceCopy, !privateCopy, onCopy {
                    let tolerance = OCCTKernel.matchTolerance(for: brep)
                    let planResult = cache.shellPlan(for: liveBrep, points: inputs.openPoints) {
                        OCCTKernel.prepareShellPlan(brep, openingAt: inputs.openPoints, tolerance: tolerance)
                    }
                    switch planResult {
                    case let .failure(error):
                        return .failure(error)
                    case let .success(plan):
                        return OCCTKernel.shellResult(
                            with: plan, thickness: inputs.thickness, corner: inputs.corner)
                    }
                }
                let tolerance = OCCTKernel.matchTolerance(for: brep)
                return OCCTKernel.shellResult(
                    brep, openingAt: inputs.openPoints, thickness: inputs.thickness,
                    tolerance: tolerance, corner: inputs.corner)
            }
            let shelled = OCCTKernel.withCancelToken(cancelToken ?? ticket?.cancelToken) {
                inputs.skipValidation && !privateCopy
                    ? OCCTKernel.withPreviewValidationSkipped(runKernel)
                    : runKernel()
            }
            switch shelled {
            case let .failure(error):
                return (nil, error.message, error.isFinal)
            case let .success(hollow):
                var result = Body(
                    id: source.id, name: source.name, transform: source.transform,
                    primitive: nil, euclidMesh: Euclid.Mesh([]), revision: revision)
                guard result.adoptBRep(hollow) else {
                    return (nil, L("The shell produced no geometry — try a thinner wall."), true)
                }
                return (result, nil, false)
            }
        }
        if onCopy { return compute() }
        return PreviewKernelGate.run(ticket, compute) ?? (nil, nil, false)
    }

    /// Whether the shell can be committed: a body picked, a non-zero (signed)
    /// thickness, and a live (non-empty) result or a pending preview build.
    var canCommitShell: Bool {
        if case .pickingShellFaces = mode {
            return shellBodyID != nil && abs(shellThickness) > 1e-6
                && (shellPreview != nil || !shellPreviewJobs.isIdle)
        }
        return false
    }

    // MARK: - Delete Face (direct modeling, spec §4.16)

    /// The body the current Delete Face pick edits (single-body, like Shell).
    var deleteFaceBodyID: BodyID?
    /// Faces toggled for removal, in pick order.
    var deleteFaceTargets: [DeleteFaceKit.Target] = []
    /// Editing an existing delete-face node (History "Edit Faces"), as for
    /// shell: the node, its consumed-body ref, and the replayed input body.
    var deleteFaceEditingFeature: FeatureID?
    var deleteFaceEditBodyRef: BodyRef?
    var deleteFaceEditSource: Body?
    var deleteFaceSourceBody: Body? {
        if let source = deleteFaceEditSource { return source }
        return deleteFaceBodyID.flatMap { session.document.body(with: $0) }
    }
    /// Live healed result, rendered in place of the source (same swap as the
    /// shell preview). Nil when the neighbours cannot close — Apply disables,
    /// which is the honest answer: §4.16 says some deletions leave a sheet
    /// body, and shipping one of those as a "solid" is worse than refusing.
    var deleteFacePreview: Body?
    var deleteFacePreviewRevision: UInt64 = 0

    /// Whether the delete can be committed: a body, at least one face, and a
    /// live healed result.
    var canCommitDeleteFace: Bool {
        if case .pickingDeleteFaces = mode {
            return deleteFaceBodyID != nil && !deleteFaceTargets.isEmpty
                && deleteFacePreview != nil
        }
        return false
    }

    // MARK: - Replace Face (direct modeling, spec §4.12)

    /// The body whose face is being replaced.
    var replaceFaceBodyID: BodyID?
    /// Stage 1's pick: the planar face to move, in that body's LOCAL space.
    var replaceSourceFace: PlanarFace?
    /// Stage 2's pick: the plane to move it onto, converted into the SOURCE
    /// body's local space — the target is routinely on a different body, and
    /// comparing a plane from one local space against a face in another is the
    /// kind of mistake that only shows up once two bodies are far apart.
    var replaceTargetPlane: (origin: SIMD3<Double>, normal: SIMD3<Double>)?
    /// Flip Alignment (§4.12): extend to the other side when both readings are
    /// geometrically valid.
    var replaceFaceFlip = false {
        didSet { if replaceFaceFlip != oldValue { updateReplaceFacePreview() } }
    }
    /// Live result, swapped in for the source body. Nil when the kit refuses.
    var replaceFacePreview: Body?
    /// Why the current pick cannot be applied, shown in the bar. Nil = fine.
    var replaceFaceRefusal: String?
    var replaceFacePreviewRevision: UInt64 = 0

    /// Which stage the pick is in, for the bar.
    var replaceFaceStage: Int { replaceSourceFace == nil ? 1 : 2 }

    var canCommitReplaceFace: Bool {
        if case .pickingReplaceFace = mode {
            return replaceFacePreview != nil
        }
        return false
    }

    /// Screen-sized edge target for a plain tap: within `edgeTapPoints` of
    /// a sharp edge the tap means that edge, not the face beside it. This is
    /// the pointer's reach and every input's floor, kept tight (a thin wall
    /// at model-mode zoom is only a few points tall, and its centre must
    /// still read as the wall — CylinderGrowShotUITests); limited to sharp
    /// dihedrals so tessellation seams never count.
    static let edgeTapPoints: Double = 5
    /// Pencil and finger reach for the same target: a tip is less precise
    /// than a pointer. On a face it is capped at a quarter of the face's
    /// width there (`touchEdgeReach`), so the middle of a face stays the face.
    static let edgeTapTouchPoints: Double = 10
    /// How far a tap just outside a body is moved into it, past the edge it
    /// was aimed at, so the re-cast ray lands on the solid (`edgeBesideBody`).
    static let edgeBesideNudgePoints: Double = 0.1
    /// Edges this close in reach are a tie (front and back edges coincide
    /// seen square on); the one nearer the eye wins.
    static let edgeBesideTiePoints: Double = 1
    static let edgeTapMinimumDihedralDegrees: Float = 45

    // MARK: - Imprint Edge (spec §4.17)

    // MARK: - Pattern (plan §B5, spec §5.7 bodies / §1.11 sketch profiles, v1)

    struct PatternState {
        enum Kind: String, CaseIterable {
            case linear = "Linear"
            case circular = "Circular"
            case alongPath = "Along Path"
        }

        /// A construction axis chosen instead of a world axis. The manual's
        /// own first stated reason to build one is "creating an axis for a
        /// circular pattern" (spec §6.2), and unlike X/Y/Z it carries a
        /// POSITION — so the pattern can spin about something other than the
        /// world origin, which is all v1 could do.
        var constructionAxisID: ConstructionAxisID?

        enum Axis: String, CaseIterable {
            case x = "X"
            case y = "Y"
            case z = "Z"

            var direction: SIMD3<Double> {
                switch self {
                case .x: SIMD3(1, 0, 0)
                case .y: SIMD3(0, 1, 0)
                case .z: SIMD3(0, 0, 1)
                }
            }

            /// In-plane direction for sketch patterns (Z folds onto X).
            var sketchDirection: SIMD2<Double> {
                self == .y ? SIMD2(0, 1) : SIMD2(1, 0)
            }
        }

        var kind: Kind = .linear
        var axis: Axis = .x
        /// Total instances, original included.
        var count = 3
        /// Adjacent-center distance (linear).
        var spacing = 6.0
        /// First→last sweep in degrees (circular; 360 closes the ring).
        var totalAngle = 360.0
        /// Body being patterned; nil for a sketch-profile pattern.
        var bodyID: BodyID?
        /// A reopened circular step's further bodies, as they were before it.
        var extraSources: [Body] = []
        /// Sketch-profile pattern (armed from extrude mode): source sketch
        /// plus the profile's entities.
        var sketchID: SketchID?
        var entityIDs: Set<UUID> = []
        /// A reopened step's line that is neither a world axis through the
        /// origin nor a construction axis (a deleted one, say): kept until
        /// another axis is picked.
        var recordedAxis: RecordedAxis?
        /// Copies turn with the ring (circular); a reopened step keeps what
        /// it recorded.
        var rotateInstances = true

        struct RecordedAxis: Equatable {
            var direction: SIMD3<Double>
            var center: SIMD3<Double>
        }

        var isSketchPattern: Bool { bodyID == nil && linear == nil && circular == nil && path == nil }

        /// Linear on bodies: the three-direction tool (`EditorViewModel+LinearPattern`).
        var linear: LinearPatternState?
        /// What it opened with, so an unchanged Apply on a step does nothing.
        var linearOpened: LinearPatternState?
        /// A reopened step's sources as they were before it.
        var linearBefore: [BodyID: Body] = [:]
        var linearDrag: LinearPatternDrag?
        /// The badge value being typed.
        var linearEditing: LinearPatternField?

        /// Circular on bodies: the 3-ring pivot tool (`EditorViewModel+CircularPattern`).
        var circular: CircularPatternState?
        /// What it opened with, so an unchanged Apply on a step does nothing.
        var circularOpened: CircularPatternState?
        /// A reopened step's sources as they were before it.
        var circularBefore: [BodyID: Body] = [:]
        var circularRingDrag: CircularPatternRingDrag?
        var circularCenterDrag = false
        /// The badge value being typed (angle or quantity).
        var circularEditing: CircularPatternField?

        /// Along Path on bodies: curve/edge chain tool (`EditorViewModel+PathPattern`).
        var path: PathPatternState?
        /// What it opened with, so an unchanged Apply on a step does nothing.
        var pathOpened: PathPatternState?
        /// A reopened step's sources as they were before it.
        var pathBefore: [BodyID: Body] = [:]
        var pathDrag: PathPatternDrag?
        /// The badge value being typed (spacing or quantity).
        var pathEditing: PathPatternField?
    }

    var patternState: PatternState? {
        didSet {
            // The rail reads only this, so a drag never rebuilds it (#139).
            let kind = patternState?.kind
            if openPatternKind != kind { openPatternKind = kind }
            fitCameraToPatternGhosts()
            syncLinearPatternResult()
        }
    }

    /// The kind of the open pattern tool, if any.
    var openPatternKind: PatternState.Kind?

    /// True when Pattern – Circular applies: one or more bodies selected, or a
    /// sketch profile armed in the extrude tool.
    var canBeginPattern: Bool { canBeginPattern(.circular) }

    /// Linear and Circular take one or more bodies or an armed sketch profile;
    /// Along Path takes one or more bodies.
    func canBeginPattern(_ kind: PatternState.Kind) -> Bool {
        if !selection.isEmpty { return true }
        if kind == .alongPath { return false }
        // The outline, not `toolContext`: the palette reads this, and must
        // not be rebuilt on every step of an arrow drag (#139).
        if case .extruding = mode, let outline = toolOutline, outline.kind == .extrude, outline.hasSketch {
            return true
        }
        return false
    }

    /// Pattern transform composed onto a body transform:
    /// world = q.act(base(x)) + t, so rotation/translation pre-compose.
    nonisolated static func composedPatternTransform(
        _ pattern: Transform3D, base: Transform3D
    ) -> Transform3D {
        var result = base
        result.rotation = simd_normalize(pattern.rotation * base.rotation)
        result.translation = pattern.rotation.act(base.translation) + pattern.translation
        return result
    }

    // MARK: - Profile fills (cached per sketch content)

    var fillCache: [SketchID: (
        entities: [SketchEntity], construction: Set<UUID>, seeds: [SIMD2<Double>],
        entries: [(id: UUID, sourceEntityIDs: Set<UUID>, area: Double, centroid: SIMD2<Double>, batch: SketchFillBatch)],
        consumed: Set<UUID>
    )] = [:]

    /// Every sketch's feature seeds, indexed once per document change: the
    /// scene rebuild and each tap ask per sketch, and a fresh walk of the
    /// feature graph per ask was O(sketches × features).
    @ObservationIgnored
    var featureSeedIndex: (changeCount: Int, seeds: [SketchID: [SIMD2<Double>]])?

    // MARK: - Toolbar actions

    // MARK: - Viewport events

    /// Counts taps on empty canvas: no body, sketch line, point or filled
    /// region under the finger. Every open rail menu closes on one.
    var emptyCanvasTapCount = 0

    // MARK: - Views popover (standard views + projection, spec §7.3)

    /// Orthographic projection toggle state (mirrored to the camera).
    var orthographicEnabled = false

    /// True while sketching with the camera off head-on; shows the Look at
    /// Sketch button. Maintained by the viewport as the camera moves AND
    /// recomputed on sketch entry — entering a sketch no longer moves the
    /// camera, so waiting for motion would hide the affordance exactly when
    /// an angled view makes it most useful.
    var lookAtSketchAvailable = false

    /// Degrees off head-on past which Look at Sketch is offered. Shared with
    /// the viewport so the button's appearance and the angle it reports agree.
    static let lookAtSketchThresholdDegrees: Double = 10

    // MARK: - View menu (spec §7.3–7.4)

    /// Perspective field of view (View ▸ Field of View…); 0 is orthographic.
    var fieldOfViewDegrees: Double = 40
    /// Last non-zero perspective field of view, restored when Orthographic is toggled off.
    var lastPerspectiveFOV: Double = 40
    var showFieldOfViewSheet = false
    /// Views ▸ Accuracy Report… (`AccuracyReportSheet`): one body measured
    /// against another, overlays and surface deviation.
    var showAccuracyReportSheet = false
    /// Set by `view.accuracyReport` over the bridge: the sheet runs this
    /// comparison as soon as it appears.
    var accuracyReportRequest: AccuracyReportRequest?

    /// View ▸ Grid Position: which world plane the grid lies in outside a
    /// sketch (a sketch always shows its own plane's grid).
    nonisolated enum GridPosition: String, CaseIterable, Sendable {
        case xy, yz, zx
        var title: String {
            switch self {
            case .xy: return L("XY Plane")
            case .yz: return L("YZ Plane")
            case .zx: return L("ZX Plane")
            }
        }
        var plane: SketchPlane {
            switch self {
            case .xy: return .worldXY
            case .yz: return .worldYZ
            case .zx: return .worldZX
            }
        }
    }

    var gridPosition: GridPosition = .xy {
        didSet { workPlane = nil }
    }

    /// The plane the grid was moved to: by a cube face or named view, or by
    /// a double-click on a face or plane (both define a sketch plane,
    /// spec §2.3). Sketch starts on it only while that
    /// view is still head-on (`planeView`); after orbiting, Sketch shows the
    /// three origin rectangles and a tap on the grid uses it. It stays after
    /// orbiting (our inference) until Reset View & Grid or Grid Position
    /// clears it.
    var workPlane: SketchPlane?

    /// View ▸ Lock Grid Size: the spacing the grid froze at, nil = follows zoom.
    var lockedGridSpacing: Double?

    /// The grid size now on screen, mm: the locked size, or the round size
    /// the zoom gives (`GridScale`). Re-read on `cameraEpoch`.
    var gridSpacingMM: Double {
        lockedGridSpacing ?? cameraControl?.currentGridSpacing ?? 1
    }

    /// What a 3D tool drag (an arrow, the move gizmo) steps by: the power of
    /// ten at or below the grid size (`GridScale.toolStep`). Sketch moves
    /// step by `gridSpacingMM` itself.
    var dragStepMM: Double {
        GridScale.toolStep(gridSpacingMM: gridSpacingMM,
                           imperial: AppSettings.shared.unit.isImperial)
    }

    /// Snap preferences for sketch drawing and editing, stepping on the grid
    /// size on screen rather than a fixed 0.5 mm.
    var sketchSnapOptions: SnapOptions {
        var options = AppSettings.shared.snapOptions
        options.gridSpacing = gridSpacingMM
        options.origin = .zero
        return options
    }

    /// How close a sketch drag must come to a grid step to settle on it:
    /// 30 % of the step (0.15 mm on the old fixed 0.5 mm grid).
    var gridCaptureWindow: Double { gridSpacingMM * 0.3 }

    /// The menu label: "Lock Grid Size (5 mm)".
    var lockGridSizeTitle: String {
        let spacing = lockedGridSpacing ?? cameraControl?.currentGridSpacing ?? 1
        return L("Lock Grid Size (\(AppSettings.shared.unit.compactLengthString(fromMM: spacing)))")
    }

    // MARK: - Flat sketch view (Settings ▸ Sketch View)

    /// The projection to put back when the sketch ends; nil while the flat
    /// sketch view isn't holding the camera.
    @ObservationIgnored
    var orthographicBeforeSketch: Bool?

    /// While sketching with Hide Model in Front of Sketch: the side of the
    /// sketch plane that stays drawn (unit normal pointing away from where
    /// the camera stood when the sketch opened). nil = nothing is cut.
    var sketchKeptNormal: SIMD3<Double>?

    /// Orbiting mid-sketch shows the whole model in 3D; Normal to Sketch
    /// brings the flat view and its cut back.
    var sketchFlat = SketchPlaneNavigation.FlatTracker()

    /// Called whenever the editor enters, leaves or switches sketches.
    /// Set around a sketch entry that leaves the camera where it is.
    @ObservationIgnored
    var sketchEntryKeepsCamera = false

    // MARK: - Plane view (double-click a plane, a face or a cube face)

    /// Looking straight at a plane in a flat projection: double-click a
    /// construction plane or a planar face, or a face of the orientation
    /// cube. Where the plane runs through the model, the part on
    /// the camera's side is cut away, so the far side shows projected onto
    /// the plane. Orbiting away ends it and restores the projection.
    struct PlaneView {
        var plane: SketchPlane
        /// A cube face or named view (spinnable), not a double-clicked face
        /// or construction plane.
        var isStandard: Bool
        /// The side kept by the cut; nil = no cut (a cube face, or a face
        /// with Hide Model in Front of Sketch off).
        var keep: SIMD3<Double>?
        /// The projection to restore.
        var orthographicBefore: Bool
        /// Unit vector toward the eye once landed. Signed, so a flight from
        /// Front to Back doesn't count as landed before it has left.
        var facing: SIMD3<Double>
        var tracker = SketchPlaneNavigation.FlatTracker()
    }

    var planeView: PlaneView?

    /// A cube face or named view shows arrows under the cube that spin the
    /// plane in 90° steps (spec §7.2).
    var canSpinPlaneView: Bool { planeView?.isStandard == true }

    /// The cut the scene draws: the open sketch's, else the plane view's.
    private var flatViewCut: (plane: SketchPlane, keep: SIMD3<Double>)? {
        if let keep = sketchKeptNormal, sketchFlat.isFlat, let plane = activeSketch?.plane { return (plane, keep) }
        if let view = planeView, let keep = view.keep { return (view.plane, keep) }
        return nil
    }

    /// Normal to Sketch is offered off head-on, and also head-on while the
    /// sketch is out of its flat view (entered from 3D, or orbited and back).
    var showsNormalToSketch: Bool {
        guard mode.isSketching else { return false }
        return lookAtSketchAvailable || (AppSettings.shared.flatSketchView && !sketchFlat.isFlat)
    }

    /// The open sketch is seen in 3D (orbited off its flat view): its closed
    /// regions show their fill and a tap inside one starts Extrude.
    var sketchRegionsShown: Bool { showsNormalToSketch }

    // MARK: - Display modes & Isolate (spec §16.2/§16.4, plan §B12)

    /// Viewport shading mode; mirrored into the scene every rebuild. Not
    /// persisted — a reopened design starts Shaded.
    var displayMode: DisplayMode = .shaded

    /// Extra low-alpha edge pass with a reversed depth test (spec §16.4).
    var showHiddenEdges = false

    /// Display Modes ▸ Surface Analysis (spec §16.4). Not persisted.
    var surfaceAnalysis: SurfaceAnalysis = .none

    /// Ground blob shadows (plan §B15); mirrored into the scene every
    /// rebuild. Not persisted, like the display mode.
    var groundShadowEnabled = false

    // MARK: - Visualization workspace (spec §14)

    enum VisualizationTab: String, CaseIterable {
        case materials = "Materials", decals = "Decals", environment = "Environment"
    }

    /// Tools ▸ Visualize: the design is lit by its environment, without grid
    /// or edges, and the Visualization panel is up.
    var visualizeActive = false
    /// An agent may enter Visualize without the panel (`view.visualize`
    /// with `panel: false`), so a screenshot or a recording shows the
    /// model alone. The hand-driven toolbar button always shows it.
    var visualizePanelHidden = false

    // MARK: Deviation preview (the Accuracy Report on the part itself)

    /// The reference body coloured by its distance to the model, when on
    /// — a display state like a section view: nothing in the document, no
    /// undo step. See `DeviationPreview`.
    var deviationPreview: DeviationPreview?
    /// While `showDeviationPreview` measures (a few seconds on a dense scan).
    var deviationPreviewComputing = false
    /// `view.deviationPreview` with `panel: false` keeps the legend off a
    /// screenshot or a recording.
    var deviationPanelHidden = false

    var visualizationTab: VisualizationTab = .materials
    /// The environment while a slider is being dragged (committed — one undo
    /// step — when the drag ends).
    var environmentDraft: VisualizationEnvironment?

    /// The environment as shown: the draft while dragging, else the design's.
    var visualizationEnvironment: VisualizationEnvironment {
        environmentDraft ?? session.document.visualization
    }

    // MARK: Decals (spec §14) — state; the editing is in DecalEditing.swift.

    /// An image picked with Add Decal…, waiting for a tap to place it.
    var pendingDecal: (name: String, image: Data, aspect: Double)?
    /// The decal whose next tap moves it (Move on the Surface).
    var movingDecalID: UUID?
    var selectedDecalID: UUID?
    /// The decals while a slider is being dragged (committed — one undo
    /// step — when the drag ends).
    var decalsDraft: [Decal]?

    /// Depth of field's Pick Focus Point: the next tap on the model sets
    /// where the camera focuses (and turns depth of field on).
    var visualizePicksFocus = false

    /// Materials on the design's bodies and faces, most used first, each once.
    var usedMaterials: [BodyMaterialSpec] {
        var counts: [(spec: BodyMaterialSpec, count: Int)] = []
        let all = session.document.bodies.flatMap { [$0.material ?? .default] + $0.faceMaterials.map(\.material) }
        for material in all {
            var spec = material
            spec.baseColorTexture = nil
            if let i = counts.firstIndex(where: { $0.spec == spec }) {
                counts[i].count += 1
            } else {
                counts.append((spec, 1))
            }
        }
        return counts.enumerated()
            .sorted { $0.element.count != $1.element.count ? $0.element.count > $1.element.count : $0.offset < $1.offset }
            .map(\.element.spec)
    }

    // MARK: - Face materials (spec §14)

    /// A face picked while visualizing: where it is remembered and, when
    /// picked, its triangles.
    struct VisualizeFace: Equatable {
        var bodyID: BodyID
        var point: SIMD3<Double>
        var normal: SIMD3<Double>
        var triangles: [Int]
    }

    /// Visualize picks single faces rather than whole bodies: a material
    /// then dresses just them.
    var visualizePicksFaces = false {
        didSet {
            guard visualizePicksFaces != oldValue else { return }
            selection = []
            visualizeFaces = []
            mode = .idle
        }
    }
    var visualizeFaces: [VisualizeFace] = []

    /// Something to put a material on: picked faces, or selected bodies.
    var visualizeHasSelection: Bool { visualizePicksFaces ? !visualizeFaces.isEmpty : !selection.isEmpty }

    /// "1 face selected", "3 bodies selected".
    var visualizeSelectionSummary: String {
        let n = visualizePicksFaces ? visualizeFaces.count : selection.count
        return visualizePicksFaces
            ? LCount(n, one: "\(n) face selected", other: "\(n) faces selected")
            : LCount(n, one: "\(n) body selected", other: "\(n) bodies selected")
    }

    @ObservationIgnored
    var faceMaterialCache: [BodyID: (revision: UInt64, faces: [FaceMaterial], triangles: [[Int]],
                                             drawn: (indices: [UInt32], revision: UInt64)?)] = [:]

    // MARK: - Materials (plan §B15)

    /// The material the Visualization panel's editor shows: the first picked face's, or the
    /// first selected body's, or the document default.
    var materialForSelection: BodyMaterialSpec {
        if visualizePicksFaces, let face = visualizeFaces.first,
           let body = session.document.body(with: face.bodyID) {
            let resolved = faceMaterialTriangles(body)
            let covering = zip(body.faceMaterials, resolved).filter { $0.1.contains(where: face.triangles.contains) }
            return covering.last?.0.material ?? body.material ?? .default
        }
        for body in session.document.bodies where selection.contains(body.id) {
            return body.material ?? .default
        }
        return .default
    }

    /// Isolate (spec §16.2): while non-nil, only these bodies render; exit
    /// restores everything. A transient view-model override — persisted
    /// per-item visibility (SetItemVisibility) is untouched.
    var isolatedBodyIDs: Set<BodyID>?

    var isIsolateActive: Bool { isolatedBodyIDs != nil }

    // MARK: - Section View (spec §16.1, plan §B11)

    /// Section plane: the picked plane plus a pull offset along its normal.
    /// Not persisted; Section Off restores the full model.
    struct SectionState: Equatable {
        var basePlane: SketchPlane
        /// Pull-arrow travel along the (unflipped) base-plane normal.
        var offset: Double = 0
        /// Flip badge: keep the other side instead.
        var flipped = false
        /// On-screen plane rectangle size (sized to the scene at pick time).
        var size: Double = 8
        /// Section Only: draw just the cut faces, not the bodies.
        var sectionOnly = false
        /// 2D Section View: head-on and orthographic. Holds the projection
        /// to restore on leaving it.
        var orthographicBefore2D: Bool?
        var isTwoD: Bool { orthographicBefore2D != nil }

        /// The side of the plane that stays visible.
        var keptNormal: SIMD3<Double> {
            let n = simd_normalize(basePlane.normal)
            return flipped ? -n : n
        }

        /// The base plane shifted by the current offset.
        var plane: SketchPlane {
            var plane = basePlane
            plane.origin += simd_normalize(basePlane.normal) * offset
            return plane
        }
    }

    var sectionState: SectionState?
    /// Axis param where the section-arrow drag grabbed (nil = screen-space
    /// fallback), and the offset when it began — the offset-plane pattern.
    var sectionDragAnchor: Float?
    var sectionDragStartOffset: Double = 0

    /// Cut faces for the current section, memoized on the plane and the
    /// bodies' mesh revisions and placements.
    @ObservationIgnored
    var sectionCapCache: (key: [String], caps: [(id: BodyID, cap: SectionCapKit.Cap)])?

    /// The bodies the section cuts interfere where: ids whose cut overlaps
    /// another body's (spec §16.1 interference highlighting).
    var sectionInterferingBodyIDs: Set<BodyID> {
        guard let section = sectionState else { return [] }
        let bodies = sectionCutBodies(of: scene)
        let caps = sectionCaps(plane: section.plane, bodies: bodies)
        let hits = SectionCapKit.interfering(caps.map(\.cap.regions))
        return Set(hits.map { caps[$0].id })
    }

    /// The document's visible, opaque bodies as drawn — what a section cuts.
    /// A tool's preview copies (not pickable) carry their source's id but are
    /// not document bodies, so they get no cap and never count as overlaps.
    private func sectionCutBodies(of scene: ViewportScene) -> [BodyDrawable] {
        scene.bodies.filter {
            !$0.isTranslucent && $0.isPickable && session.document.body(with: $0.id) != nil
        }
    }

    /// A finger tap in a selecting mode that Settings ▸ Finger Taps Select
    /// says to leave alone.
    var fingerTapIgnored: Bool {
        tapInput == .finger && !AppSettings.shared.fingerTapsSelect
    }

    // MARK: - Multi-select & area select (plan §B13, spec §8.1–8.2)

    // MARK: - Area select (plan §B13 UI, spec §8.2)

    /// Live marquee rectangle for the SwiftUI overlay; screen points in
    /// viewport coordinates. Drag direction picks the semantics and the
    /// standard visual cue: left→right window (solid border), right→left
    /// crossing (dashed).
    struct MarqueeState {
        var start: SIMD2<Double>
        var current: SIMD2<Double>
        var isWindow: Bool { current.x >= start.x }
    }

    var marqueeState: MarqueeState?

    // MARK: Press-and-hold selection (spec §8.2)

    /// Where a press-and-hold armed its marquee (viewport points): the
    /// editor draws a "ready to select" ring there until the drag starts.
    var holdSelectArmedPoint: SIMD2<Double>?

    /// Hold-to-select works where a touch selects: the passive modes.
    var canHoldSelect: Bool {
        // A reopened offset step takes taps on its faces only.
        if isEditingOffsetFaceStep { return false }
        switch mode {
        case .idle, .selected, .editingPrimitive, .faceSelected: return true
        default: return false
        }
    }

    // MARK: - Select Through (plan §B13, spec §8.3)

    struct SelectThroughCandidate: Identifiable {
        enum Target {
            case body(BodyID)
            case face(PickHit)
            case profile(SketchID, SIMD2<Double>)
        }
        let id: String
        let name: String
        let target: Target
        var isBody: Bool { if case .body = target { return true }; return false }
    }

    /// Long-press hit list (front→back); non-nil presents the popup menu.
    var selectThroughCandidates: [SelectThroughCandidate]?

    // MARK: - Primitive dimension editing

    /// The primitive being edited, if the mode says so.
    var editingPrimitiveBody: Body? {
        guard case .editingPrimitive(let id) = mode else { return nil }
        return session.document.body(with: id)
    }

    // MARK: - Linear Pattern result

    /// True while Apply waits for the running result (the Computing card).
    var isComputingLinearPattern = false
    /// The running result build's token; a newer request cancels it.
    var linearResultToken: CancelToken?
    /// Bumped by every request; a result for an older one is dropped.
    @ObservationIgnored
    var linearResultRequestID = 0
    /// What the current request builds, nil when none is wanted.
    @ObservationIgnored
    var linearResultKey: LinearPatternResultKey?
    /// The result for the current request, once it lands.
    var linearResult: LinearPatternLanded?
    @ObservationIgnored
    var linearResultRevision: UInt64 = 0
    /// Ghost drawables need ids of their own (the result may wear the body's).
    @ObservationIgnored
    var linearGhostIDs: [BodyID: BodyID] = [:]

    // MARK: - Booleans

    /// True while Apply waits for the running preview (the Computing card).
    var isComputingBoolean = false
    /// The running preview's token; a newer request cancels it.
    var booleanCancelToken: CancelToken?

    /// The armed Union / Subtract / Intersect: its sets and keep toggles.
    var booleanTool: BooleanToolState?
    /// Bumped by every preview request; a result for an older one is dropped.
    var booleanRequestID = 0
    /// The bodies the current request reads: another document change keeps
    /// its result, a change to one of these asks again.
    @ObservationIgnored
    var booleanRequestInputs: [BooleanToolInput] = []
    /// The result for the current request, once it lands.
    var booleanResult: BooleanToolResult?
    /// Stamps each landed result's drawables.
    var booleanPreviewRevision: UInt64 = 0
    /// Apply was pressed while the preview still ran: commit when it lands.
    var booleanApplyPending = false
    /// Ids the kept copies get, per target, stable while the tool is armed.
    @ObservationIgnored
    var booleanCopyIDs: [BodyID: BodyID] = [:]
    /// Ghost drawables need ids of their own (the result may wear the body's).
    @ObservationIgnored
    var booleanGhostIDs: [BodyID: BodyID] = [:]

    /// Editing an existing boolean step (History "Edit Tool"): the tool opens
    /// on the step's sets and previews from the bodies it read.
    var booleanEditingFeature: FeatureID?
    /// The step's input bodies, replayed, in document order.
    var booleanEditInputs: [Body]?
    /// What the edited step was built from when the edit began.
    @ObservationIgnored
    var booleanEditKey: UInt64?

    // MARK: - Body operand re-pick (History "Edit Body" on mirror / pattern / transform)

    // MARK: - Face operand re-pick (History "Edit Face" on push/pull and the face tools)

    /// The body a face re-pick resolves against: the node's CONSUMED input,
    /// replayed — the document's copy already carries the push / move.
    var featureFaceEditSource: Body?

    // MARK: - Profile re-pick (History "Edit Profile" on extrude / draft / revolve / sweep)

    /// The status pill's prompt while a profile is being re-picked.
    var featureProfilePickPrompt: String? {
        guard case let .pickingFeatureProfile(id) = mode,
              let node = session.document.features.node(id) else { return nil }
        return L("Tap the profile for \(node.name)")
    }

    /// The status pill's prompt while a face operand is being re-picked.
    var featureFacePickPrompt: String? {
        guard case let .pickingFeatureFace(id) = mode,
              let node = session.document.features.node(id) else { return nil }
        return L("Tap the face for \(node.name)")
    }

    /// The status pill's prompt while a body operand is being re-picked.
    var featureBodyPickPrompt: String? {
        guard case let .pickingFeatureBody(id) = mode,
              let node = session.document.features.node(id) else { return nil }
        return L("Tap the body for \(node.name)")
    }

    #if DEBUG
    /// Test hook: counts analytic vs Euclid fallback boolean runs.
    nonisolated enum BooleanRunDebug {
        private static let state = OSAllocatedUnfairLock(
            initialState: (occtOffMain: 0, occtMain: 0, euclid: 0))
        static var occtOffMainCalls: Int { state.withLock { $0.occtOffMain } }
        static var occtMainCalls: Int { state.withLock { $0.occtMain } }
        static var euclidFallbackCalls: Int { state.withLock { $0.euclid } }
        nonisolated(unsafe) static var buildDelay: Double = 0
        static func recordOCCT() {
            let onMain = Thread.isMainThread
            state.withLock {
                if onMain { $0.occtMain += 1 } else { $0.occtOffMain += 1 }
            }
        }
        static func recordEuclidFallback() { state.withLock { $0.euclid += 1 } }
        static func reset() {
            state.withLock { $0 = (0, 0, 0) }
            buildDelay = 0
        }
    }
    #endif

    // MARK: - Profile tools (Extrude / Revolve)

    struct ToolContext {
        /// Which tool this is: a drag rewrites the context in place and keeps
        /// it; a new tool (even one replacing another directly) gets a new one.
        let instance = UUID()

        enum Kind {
            case extrude(distance: Double)
            /// Axis is a line in sketch-plane coordinates; angle in degrees;
            /// elevation in mm along the axis direction over the whole turn
            /// (signed, 0 = a flat revolve).
            case revolve(axis: RevolveAxis, angle: Double, elevation: Double)
            /// Sweep the profile along a world-space polyline spine (plan §B1);
            /// the `design` decides the solid.
            case sweep(spine: [SIMD3<Double>], design: SweepDesign)
            /// Loft through `loftSections` in pick order; the `design` holds
            /// their refs and the end settings.
            case loft(design: LoftDesign)
        }

        var profile: Profile
        var holes: [Profile]
        var plane: SketchPlane
        /// Sketch that produced the profile (nil for face extrudes).
        var sketchID: SketchID?
        /// The body whose face is being pushed/pulled (nil for sketch profiles).
        var sourceBody: BodyID?
        /// Face triangles for the selection highlight (face extrudes).
        var faceTriangles: [Int] = []
        /// Set when pushing/pulling a body's cylindrical side: distance is a
        /// RADIAL delta (grows/shrinks the radius), not an axial extrusion.
        var cylinderFace: FaceTopology.CylindricalFace?
        /// True when the selection is a CURVED smooth face (a twisted wall, a
        /// blend, …) picked whole rather than a planar patch. It highlights and
        /// can be measured or deleted, but push/pull and the face transforms all
        /// assume a plane, so they stay off for it.
        var curvedRegion = false
        /// Offset Face (spec §4.2) — what a tapped face of an analytic body
        /// opens: the arrow moves the face along its normal
        /// and the neighbours extend or trim, with no Boolean. Kept while
        /// `faceExtrudes` switches the arrow to Extrude, so the bar can switch
        /// back. Empty for a mesh body (nothing to offset) and for sketch
        /// tools; more than one after additive taps on other faces of the
        /// same body (multi-select offsets them all by the same distance).
        var offsetTargets: [OffsetFaceKit.Target] = []
        /// The bar's Extrude switch on a face that could be offset: the arrow
        /// then push/pulls the face's own prism with its Boolean — the only
        /// way to make a new body off a face or cut through.
        var faceExtrudes = false
        /// How the Offset Face bar reads its number.
        var offsetDistanceType: OffsetFaceKit.DistanceType = .offset
        /// A picked round's centre line, body-local, start and end (empty
        /// otherwise): drawn through the round while the tool is on it, as
        /// a mark of the centre of the radius.
        var roundAxis: [SIMD3<Double>] = []
        /// A face push/pull's last distance whose result built. A drag past
        /// it keeps that preview on screen with the arrow red, and
        /// letting go returns to it.
        var lastBuiltDistance: Double?
        /// The source body's `meshRevision` the preview was built from
        /// (Offset Face, analytic Push/Pull, and analytic Face-Prism Extrude):
        /// the commit reuses the preview only for that source.
        var previewSourceRevision: UInt64?
        /// The latest Offset Face preview the kernel refused (not for time):
        /// a commit at exactly that distance from that source reports it
        /// without running the kernel again.
        var offsetFaceRefused: (distance: Double, sourceRevision: UInt64, message: String)?
        /// The latest Face-Prism Extrude preview the kernel refused (not for
        /// time): a subtract commit at exactly that distance from that source
        /// reports it without running the kernel again.
        var facePrismRefused: (distance: Double, sourceRevision: UInt64, message: String)?
        /// The fillet or chamfer feature that made the picked face, when one
        /// did: the bar's Edit Fillet / Edit Chamfer reopens it (its edges, all
        /// of them, at a new size).
        var blendFeature: (id: FeatureID, kind: BlendKind)?
        var kind: Kind
        /// Extra fills added while extruding (multi-profile: union of prisms).
        var extraProfiles: [(profile: Profile, holes: [Profile])] = []
        /// Entities already chained into the sweep path (tap order).
        var sweepPathEntityIDs: [UUID] = []
        /// Ordered loft sections (seeded with the armed profile or face; taps
        /// append), in step with the design's refs.
        var loftSections: [LoftToolSection] = []
        /// Every profile tapped while extruding a sketch, in tap order: the
        /// first is `profile`, the others of its sketch are also in
        /// `extraProfiles`. Loft starts from all of them.
        var pickedProfiles: [LoftToolSection] = []
        /// Armed on shapes selected before the tool, not by a tap on a fill.
        /// With a single shape, the first tap on it is the one that would
        /// otherwise arm the tool, so it keeps it instead of finishing it.
        var armedFromSelection = false
        /// The step this tool is editing, from its History row.
        var stepEdit: HistoryStepEdit?
        /// Boolean badge: manual result override (auto = sample-point rules).
        var booleanOverride: BooleanOverride = .auto
        /// The Result is settled for this tool: picked by the person, or
        /// Auto made concrete when the first arrow drag was let go of
        /// (`settleAutoResultOnRelease`). Never re-decided after that.
        var resultSettled = false
        /// Symmetric sides: solid centered on the plane, total depth 2×.
        var symmetric = false
        /// False when committing now would fail (arrow renders red).
        var isPendingValid = true
        /// True while the preview should REPLACE the source body in the scene
        /// (face push/pull: the preview is the whole modified body, not an
        /// overlapping tool prism).
        var previewReplacesSource = false
        var previewRevision: UInt64 = 1
        var preview: Body?

        /// A push/pull of an existing body's planar face (vs. a fresh sketch
        /// extrude). These need a coincident-wall-safe truncation, not a
        /// same-cross-section boolean.
        var isFaceOperation: Bool { sourceBody != nil && !faceTriangles.isEmpty }
        /// Profiles of more than one sketch are picked: there is nothing to
        /// extrude, only to loft.
        var spansSketches: Bool { Set(pickedProfiles.compactMap(\.sketchID)).count > 1 }
        /// The armed profile, another picked one or a loft section is on this
        /// sketch: the tool can't outlive it.
        func uses(_ id: SketchID) -> Bool {
            sketchID == id || (pickedProfiles + loftSections).contains { $0.sketchID == id }
        }
        var isCylinderRadial: Bool { cylinderFace != nil }
        /// The arrow offsets the face (no Boolean) rather than extruding it.
        var isOffsetFace: Bool { !offsetTargets.isEmpty && !faceExtrudes }
        /// The bar's Extrude on a flat face: the face's prism with a
        /// Boolean, like a sketch profile's, not the face moved.
        var extrudesFacePrism: Bool { faceExtrudes && !offsetTargets.isEmpty && !curvedRegion }
        /// With `extrudesFacePrism`, the prism the commit adds or cuts, while
        /// `preview` shows the body it leaves (`applyFacePrismOutcome`).
        var prismTool: Body?
        /// Radius / Diameter on one round: the round is re-made at a new
        /// radius, still tangent, instead of its surface being offset.
        var reblendsFace: Bool {
            isOffsetFace && offsetTargets.count == 1 && offsetTargets[0].blendRadius != nil
                && (offsetDistanceType == .radius || offsetDistanceType == .diameter)
        }
        /// The distance types the Offset Face bar offers: a face's own, or
        /// plain Offset for several.
        var offsetDistanceTypes: [OffsetFaceKit.DistanceType] {
            offsetTargets.count == 1 ? offsetTargets[0].distanceTypes
                : offsetTargets.isEmpty ? [] : [.offset]
        }

        var distance: Double? {
            switch kind {
            case .extrude(let distance):
                return distance
            case .revolve, .sweep, .loft:
                return nil
            }
        }

        var angle: Double? {
            if case .revolve(_, let angle, _) = kind { return angle }
            return nil
        }

        var elevation: Double? {
            if case .revolve(_, _, let elevation) = kind { return elevation }
            return nil
        }

        /// The Sweep tool's path and settings (nil for any other tool).
        var sweepDesign: SweepDesign? {
            if case .sweep(_, let design) = kind { return design }
            return nil
        }

        /// The Loft tool's sections and settings (nil for any other tool).
        var loftDesign: LoftDesign? {
            if case .loft(let design) = kind { return design }
            return nil
        }
    }

    var toolContext: ToolContext? {
        didSet {
            // A tool closing, opening or being replaced by another ends the
            // tool a pending commit belongs to (see `toolGeneration`).
            if oldValue?.instance != toolContext?.instance { toolGeneration &+= 1 }
            // Leaving a revolve any way (cancel, commit, undo, delete, another
            // tool, back to Extrude) drops its jobs, timers, cache and handle.
            if oldValue?.angle != nil,
               toolContext?.angle == nil || toolContext?.instance != oldValue?.instance {
                resetRevolveState()
            }
            // The same for a sweep.
            if oldValue?.sweepDesign != nil,
               toolContext?.sweepDesign == nil || toolContext?.instance != oldValue?.instance {
                resetSweepState()
            }
            // And a loft.
            if oldValue?.loftDesign != nil,
               toolContext?.loftDesign == nil || toolContext?.instance != oldValue?.instance {
                resetLoftState()
            }
            // Kept in step, and written only when it differs: a drag on the
            // arrow sets `toolContext` on every step and leaves this alone.
            let outline = toolContext.map(ToolOutline.init)
            // A Done looking for touched bodies belongs to the tool as it
            // was: another tool, or Sweep or Loft back to Extrude, drops it.
            if isComputingFaceCommit,
               oldValue?.instance != toolContext?.instance || outline?.kind != toolOutline?.kind {
                abandonFaceCommit()
            }
            if outline != toolOutline { toolOutline = outline }
            // A tool closed mid-drag (cancel, commit, undo, delete) must not
            // leave the face-drag throttle on for the next tool: a typed value
            // there would hit a skipped frame with no drag end to catch up.
            if toolContext == nil {
                // Its arrow's text field goes too (Shell and Offset Plane
                // use the flag with no context of their own).
                if oldValue != nil { editingExtrudeArrow = false }
                showToolOptions = false
                resetExtrudeEntryClaim()
                offsetFaceRefusal = nil
                isDraggingFace = false
                faceDragInBackground = false
                facePreviewIsStale = false
                // A face commit waiting for the kernel belongs to the tool
                // that just closed: abandon it.
                abandonFaceCommit()
                // A background preview still running belongs to the tool
                // that just closed.
                settleFacePreviewJobs()
                clearApproximateFacePreview(dropLoop: true)
                facePreviewSourceCopy = FacePreviewSourceCopy()
                cachedPreviewFace = nil
                OCCTKernel.forgetPushPullCache()
            }
        }
    }

    // MARK: Revolve preview (EditorViewModel+RevolvePreview)

    /// The `ApproximateRevolve` plan for the armed profile and axis; a drag
    /// tick never re-plans.
    var revolvePlanCache: (key: RevolvePlanKey, plan: ApproximateRevolve.Plan)?
    /// The cheap mesh shown while the exact build is pending or a drag is
    /// under way (world space). Never committed.
    internal(set) var approximateRevolvePreview: (mesh: RenderMesh, edges: FeatureEdgeSet, angle: Double,
                                                elevation: Double, revision: UInt64)?
    var approxRevolveRevision: UInt64 = 0
    var revolvePauseGeneration: UInt64 = 0
    /// Bumped by `resetRevolveState`: results from before it are dropped.
    var revolveGeneration: UInt64 = 0
    var revolvePreviewJobs = PreviewJobQueue<RevolvePreviewInputs>()
    var revolvePreviewSession = ToolPreviewSession<RevolveSessionInput>()
    /// The latest exact (validated) revolve that landed, for its input.
    var revolveExact: (input: RevolveSessionInput, body: Body)?
    /// The latest input the kernel refused, with its reason.
    var revolveRefused: (input: RevolveSessionInput, message: String)?
    var revolvePreviewRevision: UInt64 = 0
    /// The ring drag in progress.
    var revolveRingDrag: RevolveRingDrag?
    /// The elevation arrow's drag in progress.
    var revolveLiftDrag: RevolveLiftDrag?
    /// The turns a coil had when its elevation went to 0 (which shows ±360),
    /// given back if the elevation leaves 0 again. The options field applies
    /// every keystroke, so typing "0.5" passes through 0. Also the turns
    /// typed while flat, which wait here for a pitch.
    var revolveAngleBeforeFlat: Double?
    /// Whether `revolveAngleBeforeFlat` was typed while flat, rather than
    /// saved from a coil. Means nothing while that is nil.
    var revolveFlatTurnsTyped = false
    /// The pitch typed or kept while the turns read 0, where the angle and
    /// elevation cannot hold one; used by the next turns value. Cleared when
    /// the angle or elevation is set any other way.
    var revolveHeldPitch: Double?
    /// Whether the options read the revolve as angle and elevation or as
    /// pitch and turns. Kept for the app session, across tools and axis picks.
    /// Switching drops turns typed while flat, which the Angle row can't show.
    /// A flattened coil's own turns stay, for when its elevation comes back.
    var revolveEntry: RevolveEntry = .angle {
        didSet {
            if revolveEntry != oldValue, revolveFlatTurnsTyped { revolveAngleBeforeFlat = nil }
        }
    }
    var isDraggingRevolve: Bool { revolveRingDrag != nil || revolveLiftDrag != nil }
    /// The handle last dragged or typed into: it is drawn blue, the other light.
    var revolveActiveHandle: RevolveHandle = .angle
    /// Why the current angle can't be built (options, pill); nil when it can.
    /// Written only on change, so the pill does not re-render per tick.
    var revolveInvalidReason: String?
    /// The options' Axis chip text for the picked axis.
    var revolveAxisLabel: String?
    /// The ring's value pill is being typed into.
    var editingRevolveAngle = false
    /// The elevation arrow's value pill is being typed into.
    var editingRevolveElevation = false

    // MARK: Sweep preview (EditorViewModel+SweepPreview)

    var sweepPreview = SweepPreviewState()
    var sweepPreviewJobs = PreviewJobQueue<SweepPreviewInputs>()
    var sweepPreviewSession = ToolPreviewSession<SweepSessionInput>()
    /// Bumped by `resetSweepState`: results from before it are dropped.
    var sweepGeneration: UInt64 = 0
    var sweepPauseGeneration: UInt64 = 0
    /// Never reset: a drawable's revision must not repeat within a session.
    var sweepMeshRevision: UInt64 = 0
    var sweepExactRevision: UInt64 = 0
    /// The twist ring's drag in progress.
    var sweepTwistDrag: RevolveRingDrag?
    /// Why the current sweep can't be built; nil when it can. Written only on
    /// change.
    var sweepInvalidReason: String?
    /// The twist ring's value pill is being typed into.
    var editingSweepTwist = false
    /// The next tap picks another profile for the sweep, not a path piece.
    var sweepPicksProfile = false

    // MARK: Loft preview (EditorViewModel+LoftPreview)

    var loftPreview = LoftPreviewState()
    var loftPreviewJobs = PreviewJobQueue<LoftPreviewInputs>()
    var loftPreviewSession = ToolPreviewSession<LoftSessionInput>()
    /// Bumped by `resetLoftState`: results from before it are dropped.
    var loftGeneration: UInt64 = 0
    var loftPauseGeneration: UInt64 = 0
    /// Never reset: a drawable's revision must not repeat within a session.
    var loftMeshRevision: UInt64 = 0
    var loftExactRevision: UInt64 = 0
    /// The magnitude arrow's drag in progress.
    var loftMagnitudeDrag: LoftMagnitudeDrag?
    /// Why the current loft can't be built; nil when it can. Written only on
    /// change.
    var loftInvalidReason: String?
    /// Why the loft shown is a mesh, not the exact solid; nil when exact.
    var loftWarning: String?
    /// The end whose magnitude pill is being typed into.
    var editingLoftMagnitude: LoftEndSide?
    /// Where Cancel goes back to for a loft started from a selected face.
    var loftReturn: (context: ToolContext, mode: EditorMode)?
    /// The same, for a loft started from faces of several bodies.
    var loftReturnPick: MixedPick?

    /// What is armed and on what, without the numbers a drag changes.
    ///
    /// `toolContext` is written on every step of an arrow drag (the distance,
    /// the preview), and SwiftUI evaluates again every view whose body read
    /// it: the tool palette and the whole bottom bar were rebuilt sixty times
    /// a second while the arrow moved (#139). A view that only needs to know
    /// *that* Extrude is armed, or whether it is symmetric, reads this, which
    /// changes when one of those facts does and at no other time. The
    /// numbers themselves (`toolContext.distance`, the angle) belong in the
    /// small views that show them.
    struct ToolOutline: Equatable {
        enum Kind: Equatable { case extrude, revolve, sweep, loft }
        var kind: Kind
        /// The profile came from a sketch (not a face of a body).
        var hasSketch: Bool
        /// A face of a body is being pushed or pulled.
        var hasSourceBody: Bool
        /// The radius of the cylinder whose side is being pulled, if that is
        /// what the tool is on.
        var cylinderRadius: Double?
        var curvedRegion: Bool
        /// Offset Face is armed (the arrow moves the face, no Boolean).
        var offsetFace: Bool
        /// The face could be offset, but the bar's Extrude switch is on.
        var canOffsetFace: Bool
        var offsetDistanceType: OffsetFaceKit.DistanceType
        var offsetDistanceTypes: [OffsetFaceKit.DistanceType]
        /// Faces picked for the offset (tangent faces not counted).
        var offsetFaceCount: Int
        /// The fillet or chamfer that made the picked face, for the bar's
        /// Edit Fillet / Edit Chamfer.
        var blendFeatureKind: BlendKind?
        var symmetric: Bool
        var booleanOverride: BooleanOverride
        var sweepPathCount: Int
        var sweepPathIDs: [UUID]
        /// The Sweep tool's choices (its path and numbers left out).
        var sweepChoices: SweepDesign?
        var loftProfileCount: Int
        /// The sections' names in order ("Profile 1", "Face 2").
        var loftSectionNames: [String]
        /// The Loft tool's choices (its magnitudes left out: a drag changes
        /// those).
        var loftChoices: LoftChoices?
        /// Profiles picked while extruding (the first included).
        var pickedProfileCount: Int
        /// An extrude whose picks span sketches: no arrow, only Loft.
        var spansSketches: Bool
        /// The step the tool is editing from History.
        var editedStep: FeatureID?
        var editsStep: Bool { editedStep != nil }

        init(_ context: ToolContext) {
            switch context.kind {
            case .extrude: kind = .extrude
            case .revolve: kind = .revolve
            case .sweep: kind = .sweep
            case .loft: kind = .loft
            }
            hasSketch = context.sketchID != nil
            hasSourceBody = context.sourceBody != nil
            cylinderRadius = context.cylinderFace?.radius
            curvedRegion = context.curvedRegion
            offsetFace = context.isOffsetFace
            canOffsetFace = !context.offsetTargets.isEmpty && context.faceExtrudes
            offsetDistanceType = context.offsetDistanceType
            offsetDistanceTypes = context.offsetDistanceTypes
            offsetFaceCount = context.offsetTargets.count
            blendFeatureKind = context.blendFeature?.kind
            symmetric = context.symmetric
            booleanOverride = context.booleanOverride
            sweepPathCount = context.sweepPathEntityIDs.count
            sweepPathIDs = context.sweepPathEntityIDs
            sweepChoices = context.sweepDesign.map {
                SweepDesign(path: [], position: $0.position, orientation: $0.orientation, corner: $0.corner)
            }
            loftProfileCount = context.loftSections.count
            loftSectionNames = context.loftSections.enumerated().map { index, section in
                section.isFace ? L("Face \(index + 1)") : L("Profile \(index + 1)")
            }
            loftChoices = context.loftDesign.map(LoftChoices.init)
            pickedProfileCount = max(context.pickedProfiles.count, 1)
            spansSketches = kind == .extrude && context.spansSketches
            editedStep = context.stepEdit?.featureID
        }
    }

    /// `toolContext` in outline; nil when no tool is armed.
    private(set) var toolOutline: ToolOutline?

    /// A 3D-create operation armed from the body-mode "Modify" palette group,
    /// waiting for the user to tap a sketch region to apply it (pick
    /// the tool, then the profile). Consumed by the next viewport tap.
    var pendingCreateTool: CreateTool?

    /// The tool options window (`ToolOptionsWindow`) is open. Closed
    /// whenever the armed tool goes away (`toolContext`'s didSet).
    var showToolOptions = false
    /// The options button's frame on screen when it opened the window, which
    /// then stays put while the button follows the arrow. The whole top tool
    /// pill's when the button is in it: the window then opens under that.
    var toolOptionsAnchor: CGRect?
    var toolOptionsOpensUnder = false
    /// The options button on screen: the canvas leaves taps on it alone.
    @ObservationIgnored weak var toolOptionsButton: ToolOptionsButton.Place?
    /// Where the person dragged the window (its top left corner).
    var toolOptionsPlace: CGPoint?
    /// The height they dragged its content to. Nil: as `ToolOptionsWindowLayout` caps it.
    var toolOptionsHeight: CGFloat?
    /// A number field in the window is being typed into: Return is its own.
    var toolOptionsEntryActive = false

    /// The primitive edit's field values while the options window edits
    /// them (`commitPrimitiveDraft`); reset whenever the edited body changes.
    var primitiveDraft: [Double] = []
    /// The size the draft was filled in from. When the body has another one
    /// by now (an undo, a drag), the draft is stale and is not pushed.
    var primitiveDraftBase: PrimitiveSpec?

    /// What is typed in the Extrude Distance field. Held here, not in the
    /// window, so the top pill's Apply can settle typed text before it
    /// commits (gotcha 37), whether or not the window is still open.
    let extrudeEntry = ExtrudeDistanceEntry()

    /// A face Move / Scale / Rotate gizmo is armed instead of a pull.
    var faceTransformActive: Bool { faceMoveActive || faceScaleActive || faceRotateActive }

    /// The armed tool has options to show (the sliders button, the window).
    var toolHasOptions: Bool {
        if let tool = bodyToolPillTool {
            return tool.hasOptions(rotateHasAxis: rotateAxisState?.hasAxis == true,
                                   rotateAroundAxisOpen: isRotateAroundAxisOpen)
        }
        guard let outline = toolOutline, !outline.spansSketches else { return false }
        return ToolRailRules.hasOptions(faceTransformActive: faceTransformActive,
                                        curvedRegion: outline.curvedRegion, offsetFace: outline.offsetFace)
    }

    /// The on-arrow value pill is on screen for the armed tool (extrude,
    /// face pull, Offset Face, diameter; Shell's is `BodyTool.hasValuePill`).
    /// Read from the outline, never from `toolContext`, so a drag does not
    /// re-evaluate whoever asks.
    var toolHasValuePill: Bool {
        ToolRailRules.valuePillUsable(toolHasValuePill: toolWantsValuePill, onScreen: valuePillOnScreen)
    }

    /// The overlays whose pills are up beside the armed tool's arrow (arrow
    /// on screen, not being edited). See `reportsOptionsPlace`.
    var valuePillClaims: Set<UUID> = []
    var valuePillOnScreen: Bool { !valuePillClaims.isEmpty }

    private var toolWantsValuePill: Bool {
        guard let outline = toolOutline, !faceTransformActive, !outline.spansSketches else { return false }
        // Sweep keeps picking its path while its twist ring is up.
        if outline.kind == .sweep { return mode == .pickingSweepPath && outline.sweepPathCount > 0 }
        // Loft's arrows are up while its sections are picked.
        if mode == .pickingLoftProfiles { return outline.loftProfileCount >= 2 }
        guard outline.kind == .extrude || outline.kind == .revolve else { return false }
        switch mode {
        case .pickingSweepPath, .pickingRevolveAxis, .pickingLoftProfiles: return false
        default: break
        }
        return !outline.curvedRegion || outline.offsetFace
    }

    /// The rail shows a lit row the options button can sit beside. Set by
    /// `ToolPaletteView`, only while that is where the setting puts it.
    var railRowLit = false

    /// Where the options button is, after the fallbacks.
    var toolOptionsLocation: ModifyToolOptionsLocation {
        if (toolOutline == nil || isFaceTranslateActive), let tool = activeBodyTool {
            return tool.optionsLocation(AppSettings.shared.modifyToolOptionsLocation,
                                        pillOnScreen: valuePillOnScreen, railRowLit: railRowLit)
        }
        return AppSettings.shared.modifyToolOptionsLocation.effective(
            hasValuePill: toolHasValuePill, hasActiveRailRow: railRowLit)
    }

    var isPickingProfileTool: Bool {
        switch mode {
        case .pickingRevolveAxis, .pickingSweepPath, .pickingLoftProfiles: return true
        default: return false
        }
    }

    var extrudeDragAnchor: Float?
    /// The push/pull source body's world-space mesh, memoised for the duration
    /// of a face drag. The source doesn't change until commit, so rebuilding it
    /// from the render blob every drag frame (Euclid deserialize + transform)
    /// was pure waste — the dominant cost behind sluggish push/pull.
    var cachedPullWorldBody: Euclid.Mesh?
    /// Distance (extrude) or angle (revolve) when the drag began.
    var toolDragStartValue: Double = 0
    /// Stable identity for the preview drawable so GPU buffers cache by revision.
    let toolPreviewID = BodyID()

    /// True when at least one visible sketch has an extrudable profile, so the
    /// body-mode "Modify" group can offer to start a 3D-create operation.
    var hasExtrudableProfile: Bool {
        session.document.sketches.contains {
            !$0.isHidden && !ProfileDetector.detectProfiles(in: $0).isEmpty
        }
    }

    // MARK: - Extrude arrow value pill

    struct ExtrudeArrowLabel {
        var world: SIMD3<Double>   // arrow-tip world position
        var text: String           // "12.0 mm" or "⌀ 24.0 mm"
        var isDiameter: Bool
        var symmetric: Bool
        /// Offers the One-sided / Symmetric extent menu (Extrude only: an
        /// offset has no symmetric reading).
        var hasExtent = true
        /// Offset Face: the ways its value can read (Offset / Total, or
        /// Offset / Radius / Diameter), and the current one. The pill offers
        /// a menu of them when there is more than one.
        var offsetTypes: [OffsetFaceKit.DistanceType] = []
        var offsetType: OffsetFaceKit.DistanceType = .offset
    }

    /// True while the on-arrow value pill is being typed into.
    var editingExtrudeArrow = false

    /// The editable value pill riding the extrude/diameter arrow, or nil.
    var extrudeArrowLabel: ExtrudeArrowLabel? {
        if let arrow = planeOffsetArrowState, let base = arrow.base {
            // Signed, like Shell: which side of the reference is the choice.
            let mid = (arrow.origin + base) / 2
            return ExtrudeArrowLabel(
                world: SIMD3(Double(mid.x), Double(mid.y), Double(mid.z)),
                text: AppSettings.shared.unit.compactLengthString(fromMM: planeOffsetDistance),
                isDiameter: false, symmetric: false, hasExtent: false)
        }
        if let arrow = shellArrowState {
            // Signed: in (positive) or out (negative) is the whole choice.
            return ExtrudeArrowLabel(
                world: SIMD3(Double(arrow.origin.x), Double(arrow.origin.y), Double(arrow.origin.z)),
                text: AppSettings.shared.unit.compactLengthString(fromMM: shellThickness),
                isDiameter: false, symmetric: false, hasExtent: false)
        }
        // Not over a Section View: its arrow is the one drawn then.
        if case .pickingBlendEdges = mode, toolContext == nil, sectionState == nil, let arrow = pullArrowState {
            return ExtrudeArrowLabel(
                world: SIMD3(Double(arrow.origin.x), Double(arrow.origin.y), Double(arrow.origin.z)),
                text: AppSettings.shared.unit.compactLengthString(fromMM: blendValue),
                isDiameter: false, symmetric: false, hasExtent: false)
        }
        guard mode != .pickingRevolveAxis,
              let context = toolContext, case .extrude(let distance) = context.kind else { return nil }
        let centroid = context.plane.toWorld(context.profile.centroid)
        // Anchor the pill at the arrow's midpoint (centred on the
        // line), nudged just off-axis so it doesn't overlap the shaft.
        let mid = centroid + context.plane.normal * (distance * 0.5)
        let unit = AppSettings.shared.unit
        if let cyl = context.cylinderFace {
            let dia = 2 * (cyl.radius + distance / max(sourceScale(context), 1e-6))
            return ExtrudeArrowLabel(
                world: mid, text: "⌀ " + unit.compactLengthString(fromMM: dia),
                isDiameter: true, symmetric: false
            )
        }
        if context.isOffsetFace {
            // Signed: in or out of the solid is the whole point of an offset.
            // Radius and Diameter read as pill does: "R 5", "⌀ 10".
            let value = offsetFaceDisplayValue ?? distance
            let prefix: String
            switch context.offsetTargets.count == 1 ? context.offsetDistanceType : .offset {
            case .radius: prefix = "R "
            case .diameter: prefix = "⌀ "
            case .offset, .total: prefix = ""
            }
            return ExtrudeArrowLabel(
                world: mid, text: prefix + unit.compactLengthString(fromMM: value),
                isDiameter: false, symmetric: false, hasExtent: false,
                offsetTypes: context.offsetDistanceTypes, offsetType: context.offsetDistanceType)
        }
        let shown = context.symmetric ? abs(distance) * 2 : abs(distance)
        return ExtrudeArrowLabel(
            world: mid, text: unit.compactLengthString(fromMM: shown),
            isDiameter: false, symmetric: context.symmetric
        )
    }

    // MARK: - Face preview debug

    #if DEBUG
    /// Test hook: how many face-preview kernel builds ran, and how many of
    /// them on the main thread.
    nonisolated enum FacePreviewDebug {
        private static let state = OSAllocatedUnfairLock(initialState: (all: 0, main: 0))
        private static let copies = OSAllocatedUnfairLock(initialState: 0)
        /// Deep copies made for Offset Face previews (`FacePreviewSourceCopy`).
        static var previewCopies: Int { copies.withLock { $0 } }
        static func recordPreviewCopy() { copies.withLock { $0 += 1 } }
        /// Background face preview jobs (given a `sourceCopy`) still inside
        /// `buildFacePreview`, abandoned ones included: a test waits for zero
        /// so a slow job it left behind cannot count builds in the next test.
        /// Not cleared by `reset()`, which would let it go negative.
        private static let inFlight = OSAllocatedUnfairLock(initialState: 0)
        static var previewJobsInFlight: Int { inFlight.withLock { $0 } }
        static func previewJobBegan() { inFlight.withLock { $0 += 1 } }
        static func previewJobEnded() { inFlight.withLock { $0 -= 1 } }
        /// Seconds an Offset Face preview job sleeps once it has its copy and
        /// passed the ticket check, outside the gate, before its kernel call.
        nonisolated(unsafe) static var previewBuildDelay: Double = 0
        static func record() {
            let onMain = Thread.isMainThread
            state.withLock { $0.all += 1; if onMain { $0.main += 1 } }
        }
        static var counts: (all: Int, main: Int) { state.withLock { $0 } }
        static func reset() {
            state.withLock { $0 = (0, 0) }; copies.withLock { $0 = 0 }
            commitBuildDelay = 0; previewBuildDelay = 0
        }
        /// Seconds the off-main commit build sleeps, outside the gate, before
        /// its kernel call (makes a slow build deterministic in tests).
        nonisolated(unsafe) static var commitBuildDelay: Double = 0
    }
    #endif

    /// The private deep copy of a source B-rep that Offset Face's background
    /// previews build on, made once per source (matched by identity on the
    /// live handle, which is kept so the identity cannot be reused). The view
    /// model owns one per tool and swaps in a fresh one when the tool closes
    /// or commits, so a job still running for an old tool never shares a copy
    /// with a new tool's job. Jobs never run concurrently on one copy: the
    /// queue keeps at most one running per view model (even after `discardAll`,
    /// the running id stays until `finish`), and the commit's off-main build
    /// makes its own copy.
    nonisolated final class FacePreviewSourceCopy: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (source: BRepHandle, copy: BRepHandle)?
        private var blendPlanEntry: (source: BRepHandle, edgeIndices: [Int]?, points: [SIMD3<Double>], plan: OCCTKernel.BlendPlan)?
        private var shellPlanEntry: (source: BRepHandle, points: [SIMD3<Double>], plan: OCCTKernel.ShellPlan)?
        private var offsetFacePlanEntry: (source: BRepHandle, points: [SIMD3<Double>], plan: OCCTKernel.OffsetFacePlan)?
        private var reblendPlanEntry: (source: BRepHandle, points: [SIMD3<Double>], plan: OCCTKernel.ReblendPlan)?
        private var placedCopyEntry: (source: BRepHandle, transform: Transform3D, placed: BRepHandle)?
        private var copySecondsTotal: TimeInterval = 0
        init() {}
        /// Total time spent making deep copies, so a preview job's budget
        /// can leave out the per-drag copy it may have made.
        var copySeconds: TimeInterval {
            lock.lock(); defer { lock.unlock() }
            return copySecondsTotal
        }
        /// The cached copy of `source`, or `make`'s, cached when it succeeds.
        /// One lock around lookup and copy, so two callers could never make
        /// two copies (the main actor never takes this lock).
        func copy(of source: BRepHandle,
                  orMake make: () -> Result<BRepHandle, OCCTOpError>) -> Result<BRepHandle, OCCTOpError> {
            lock.lock(); defer { lock.unlock() }
            if let entry, entry.source === source { return .success(entry.copy) }
            let started = Date()
            let made = make()
            copySecondsTotal += Date().timeIntervalSince(started)
            if case let .success(copy) = made { entry = (source, copy) }
            return made
        }

        func blendPlan(for source: BRepHandle, edgeIndices: [Int]?, points: [SIMD3<Double>],
                       orMake make: () -> Result<OCCTKernel.BlendPlan, OCCTOpError>)
            -> Result<OCCTKernel.BlendPlan, OCCTOpError> {
            lock.lock(); defer { lock.unlock() }
            if let blendPlanEntry, blendPlanEntry.source === source,
               blendPlanEntry.edgeIndices == edgeIndices, blendPlanEntry.points == points {
                return .success(blendPlanEntry.plan)
            }
            let made = make()
            if case let .success(plan) = made {
                blendPlanEntry = (source, edgeIndices, points, plan)
            }
            return made
        }

        func shellPlan(for source: BRepHandle, points: [SIMD3<Double>],
                       orMake make: () -> Result<OCCTKernel.ShellPlan, OCCTOpError>)
            -> Result<OCCTKernel.ShellPlan, OCCTOpError> {
            lock.lock(); defer { lock.unlock() }
            if let shellPlanEntry, shellPlanEntry.source === source, shellPlanEntry.points == points {
                return .success(shellPlanEntry.plan)
            }
            let made = make()
            if case let .success(plan) = made {
                shellPlanEntry = (source, points, plan)
            }
            return made
        }

        func offsetFacePlan(for source: BRepHandle, points: [SIMD3<Double>],
                            orMake make: () -> Result<OCCTKernel.OffsetFacePlan, OCCTOpError>)
            -> Result<OCCTKernel.OffsetFacePlan, OCCTOpError> {
            lock.lock(); defer { lock.unlock() }
            if let offsetFacePlanEntry, offsetFacePlanEntry.source === source,
               offsetFacePlanEntry.points == points {
                return .success(offsetFacePlanEntry.plan)
            }
            let made = make()
            if case let .success(plan) = made {
                offsetFacePlanEntry = (source, points, plan)
            }
            return made
        }

        func reblendPlan(for source: BRepHandle, points: [SIMD3<Double>],
                         orMake make: () -> Result<OCCTKernel.ReblendPlan, OCCTOpError>)
            -> Result<OCCTKernel.ReblendPlan, OCCTOpError> {
            lock.lock(); defer { lock.unlock() }
            if let reblendPlanEntry, reblendPlanEntry.source === source,
               reblendPlanEntry.points == points {
                return .success(reblendPlanEntry.plan)
            }
            let made = make()
            if case let .success(plan) = made {
                reblendPlanEntry = (source, points, plan)
            }
            return made
        }

        func placedCopy(for source: BRepHandle, transform: Transform3D,
                        orMake make: () -> Result<BRepHandle, OCCTOpError>)
            -> Result<BRepHandle, OCCTOpError> {
            lock.lock(); defer { lock.unlock() }
            if let placedCopyEntry, placedCopyEntry.source === source,
               placedCopyEntry.transform == transform {
                return .success(placedCopyEntry.placed)
            }
            let made = make()
            if case let .success(placed) = made {
                placedCopyEntry = (source, transform, placed)
            }
            return made
        }
    }

    /// A face preview's inputs, snapshotted on the main actor so the kernel
    /// call can run anywhere (`buildFacePreview`).
    nonisolated struct FacePreviewInputs: Sendable {
        nonisolated enum Op: Sendable {
            /// Offset Face: the picked faces moved `local` mm (body-local).
            /// `flat` is the one flat face picked, checked by
            /// `OCCTKernel.checkedOffsetFacesResultWithAncestry`.
            case offset(points: [SIMD3<Double>], local: Double, flat: PlanarFace?)
            /// Offset Face's Radius / Diameter on a round: re-made at `radius`.
            case reblend(points: [SIMD3<Double>], radius: Double)
            /// Planar push/pull, `local` mm along the face normal.
            case pushPull(face: PlanarFace, local: Double)
            /// The Offset Face bar's Extrude: the body (placed in world)
            /// with the face's prism, `zMin…zMax` along `plane`'s normal,
            /// added or cut (`booleanOp`). The result is in world space.
            case prism(outer: [SIMD2<Double>], conic: OCCTKernel.ConicSpec?,
                       segments: [Profile.Segment], holes: [OCCTKernel.ExtrudeHole],
                       plane: SketchPlane, zMin: Double, zMax: Double, booleanOp: Int,
                       faceSamplePoint: SIMD3<Double>? = nil)
        }
        let source: Body
        /// The world distance asked for (what `lastBuiltDistance` records).
        let distance: Double
        let isOffsetFace: Bool
        let op: Op
        /// A face-prism Extrude preview (told apart from push/pull's).
        var isPrism = false
        /// Skip post-op `BRepCheck_Analyzer` / `ShapeFix` during live drags;
        /// release settle and commit validate before replacing the body.
        var skipValidation = false
    }

    // MARK: Background face previews

    /// The face drag's kernel previews (latest wins, one running).
    var facePreviewJobs = PreviewJobQueue<FacePreviewInputs>()
    /// The private source copy background face previews build on; replaced
    /// when the tool closes (jobs capture the instance they started with).
    var facePreviewSourceCopy = FacePreviewSourceCopy()
    /// `setOffsetFaceDisplayValue` is applying a typed value: its preview
    /// goes to the background like a drag frame's.
    var offsetFaceValueTyped = false
    /// A face drag is on: its previews run in the background. Cleared at
    /// the drag's end, which settles the value let go at on the spot.
    var faceDragInBackground = false
    /// Shared drag-settle and detached-commit state for face preview tools.
    var facePreviewSession = ToolPreviewSession<Double>()
    var faceLatestRequestSkippedValidation = false
    /// Cached per-drag face loop for `ApproximatePreview.prism`.
    var approxFaceLoop: ApproximatePreview.FaceLoop? {
        didSet { if approxFaceLoop == nil { approxFaceSourceCache = ApproximateResult.SourceCache() } }
    }
    /// The drag's mesh-result jobs (latest wins, one running, off the main
    /// actor) and the source body's Euclid mesh they share.
    var approxFaceResultJobs = PreviewJobQueue<ApproximateResult.Request>()
    var approxFaceSourceCache = ApproximateResult.SourceCache()
    var approxFaceResultRevision: UInt64 = 0
    /// The newest landed mesh result of the approximate drag (body-local,
    /// the slab cut from or fused to the source); what the scene draws.
    /// `distance` is the drag distance it was built for.
    /// `isAdditive` is the sign it was built for: the scene ignores a result
    /// whose sign no longer matches the current drag.
    internal(set) var approximateFaceResult: (mesh: RenderMesh, edges: FeatureEdgeSet, distance: Double, isAdditive: Bool, revision: UInt64)?
    /// Monotonic revision for the approximate drawable in `GPUResourceCache`.
    var approxFaceRevision: UInt64 = 0
    /// Current approximate drag preview (kept separate from `toolContext.preview`
    /// so commit reuse never mistakes it for a B-rep result).
    internal(set) var approximateFacePreview: (mesh: RenderMesh, distance: Double, isAdditive: Bool, revision: UInt64, edges: FeatureEdgeSet?)?
    /// Generation counter cancelling superseded pause-debounce tasks.
    var approxPauseGeneration: UInt64 = 0
    /// True while `beginSettlingFaceDrag` submits the release kernel job.
    var suppressApproximatePreview = false
    #if DEBUG
    static var approxPauseDelay: Double = 0.2
    #else
    static let approxPauseDelay: Double = 0.2
    #endif

    /// This face drag found the exact preview too slow (a job took longer
    /// than `exactFaceDragBudget`): it falls back to the approximate mesh per
    /// tick with the exact preview on pause. Reset per drag.
    var faceDragExactTooSlow = false
    /// This face drag has shown an exact preview, so the approximate stopgap
    /// is no longer built per tick (fast mode). Reset per drag.
    var faceDragShownExact = false
    #if DEBUG
    /// Longest an exact face preview job may take before a face drag falls
    /// back to the approximate mesh preview for the rest of the drag.
    static var exactFaceDragBudget: TimeInterval = 0.12
    #else
    static let exactFaceDragBudget: TimeInterval = 0.12
    #endif

    /// A background face drag tick on a fast body: the exact preview is
    /// submitted every tick (latest wins).
    var isFastFaceDragTick: Bool {
        faceDragInBackground && isDraggingFace && !suppressApproximatePreview && !faceDragExactTooSlow
    }

    /// The drag has ended and its last background request is still
    /// outstanding: the value let go at lands through `finishFacePreviewJob`,
    /// which then runs `finishFaceDragSettle`. The main actor never waits for it.
    var isSettlingFaceDrag: Bool { facePreviewSession.isSettlingDrag }
    /// A face commit is waiting for the kernel (a preview job landing, or its
    /// own off-main-actor build), or an Extrude, Sweep or Loft for the bodies
    /// it touches (`TouchSearch`) or for its result (the replay, or the mesh
    /// boolean after it): the "Computing…" card shows meanwhile and further
    /// commit / drag input is ignored.
    var isComputingFaceCommit: Bool {
        facePreviewSession.isComputingCommit || (isRunningToolCommit && toolContext?.angle == nil)
    }

    /// The picked planar face, found once per source mesh and seed: it
    /// does not change while the drag runs, and re-finding it was ≈11 ms a
    /// frame on the armrest plate.
    var cachedPreviewFace: (body: BodyID, revision: UInt64, seed: Int,
                                    face: FaceTopology.PlanarFace)?

    /// Mesh push/pull drag throttle: skip a frame while the last mesh
    /// preview is still "paying off", so a slow one never holds the main
    /// thread for most of the drag. The kernel previews run in the
    /// background instead (`facePreviewJobs`) and need none.
    var facePreviewDuration: TimeInterval = 0
    var facePreviewFinished: TimeInterval = 0
    var isDraggingFace = false
    /// A frame was skipped: the preview lags the value until the drag ends.
    var facePreviewIsStale = false
    /// The last mesh push could not build its prism — told apart from a push
    /// through the whole body when the commit reports why nothing came out.
    var facePushNotBuilt = false

    var shouldSkipFacePreviewFrame: Bool {
        // Only mid-drag: the frame a drag's end settles always computes.
        guard faceDragInBackground, facePreviewDuration > 0.05 else { return false }
        return ProcessInfo.processInfo.systemUptime - facePreviewFinished < facePreviewDuration
    }

    // MARK: - Offset Face (spec §4.2)

    /// Why the pending Offset Face cannot be built (the arrow is red), for
    /// the bar. Nil = it builds, or nothing is pending.
    var offsetFaceRefusal: String?

    /// The picked round's centre line in world space while Offset Face is on
    /// a single round (it is drawn through the round).
    var offsetRoundAxisLine: (start: SIMD3<Double>, end: SIMD3<Double>)? {
        guard let context = toolContext, context.isOffsetFace,
              context.offsetTargets.count == 1, context.roundAxis.count == 2,
              let body = faceToolSource(context) else { return nil }
        return (body.transform.applying(to: context.roundAxis[0]),
                body.transform.applying(to: context.roundAxis[1]))
    }

    /// The Offset Face bar's number, read as the chosen distance type (an
    /// offset, the total thickness, the new radius or diameter), in world
    /// millimetres.
    var offsetFaceDisplayValue: Double? {
        guard let context = toolContext, context.isOffsetFace,
              let distance = context.distance else { return nil }
        guard context.offsetTargets.count == 1, context.offsetDistanceType != .offset else {
            return distance
        }
        let scale = max(sourceScale(context), 1e-6)
        return OffsetFaceKit.value(for: distance / scale, type: context.offsetDistanceType,
                                   target: context.offsetTargets[0]).map { $0 * scale }
    }

    /// The stage of a tool's Done now queued or running — its replay, or the
    /// mesh boolean after it (see `commitToolResult`). Belongs to the tool
    /// that asked: once that tool closes, `toolGeneration` has moved on, the
    /// result still lands and this no longer counts.
    var toolCommit: (ticket: RebuildTicket, generation: Int)?

    /// The screen is gone and a Done is still computing (see `close(then:)`).
    var isClosing = false

    /// The current tool's Done is still on its way into the document.
    var isRunningToolCommit: Bool {
        guard let toolCommit else { return false }
        return toolCommit.generation == toolGeneration && !toolCommit.ticket.isLanded
            && session.isRebuildPending
    }

    /// Bumped whenever a tool opens or closes. A commit captures it; when its
    /// replay lands under a different value the user cancelled or moved on,
    /// so the result is kept but the tool's UI follow-ups are skipped.
    var toolGeneration = 0

    /// True when `sketch` has a closed region outside `used`: a region whose
    /// inside point `used` does not contain. Holes inside `used` do not
    /// count (they are part of what was extruded around).
    nonisolated static func sketchHasRegionsBeyond(_ used: Profile, in sketch: Sketch) -> Bool {
        let all = ProfileDetector.detectProfiles(in: sketch)
        return sketchHasRegionsBeyond([(used, ProfileDetector.holes(of: used, among: all))],
                                      earlierSeeds: [], in: sketch)
    }

    /// True when some region of `sketch` is neither covered by one of `used`
    /// (inside its outline and outside all its holes — what sits in a hole,
    /// like the inner circles of a ring, was NOT used) nor the region an
    /// earlier feature's seed point lies in.
    nonisolated static func sketchHasRegionsBeyond(
        _ used: [(outer: Profile, holes: [Profile])], earlierSeeds: [SIMD2<Double>], in sketch: Sketch
    ) -> Bool {
        let all = ProfileDetector.detectProfiles(in: sketch)
        // An earlier seed marks the INNERMOST region around it as used.
        let seeded = earlierSeeds.compactMap { seed in
            all.filter { $0.contains(seed) }.min { abs($0.area) < abs($1.area) }?.id
        }
        return all.contains { profile in
            let point = profile.interiorPoint
            return !seeded.contains(profile.id)
                && !used.contains { region in
                    region.outer.contains(point) && !region.holes.contains { $0.contains(point) }
                }
        }
    }

    // MARK: - Revolve axis picking

    // MARK: - Sweep path picking (plan §B1, spec §4.11)

    // MARK: - Loft (plan §B2, spec §4.5 profiles-only)

    // MARK: - Tool drag (extrude: pull along the plane normal)

    /// Degrees per world unit of screen-space drag for Rotate Around Axis
    /// (Revolve drags its ring, `RevolveRingDrag`).
    static let revolveDegreesPerWorldUnit: Double = 30

    // MARK: - Sketch mode

    // MARK: - Spline tool (spec §1.4)

    /// Fit Point (the curve runs through each design point) or Control Point
    /// (the points are a control polygon). See `SplineConstruction`. Starts as
    /// Settings ▸ Default Spline Type; the Spline bar switches it for the
    /// session. Splines are drawn by strokes only (one segment each); taps
    /// place nothing.
    var splineType: SplineType = AppSettings.shared.defaultSplineType
    let splinePreviewID = UUID()

    var splineInstruction: String {
        // The mode's hint stays up while placing, as in the reference app.
        splineType == .control
            ? L("Draw connecting lines. This creates a polyline that guides the shape of the curve.")
            : L("Draw a curve segment, then lift the pencil. Draw more connecting segments.")
    }

    // MARK: Spline strokes

    /// A pencil stroke with Spline armed draws ONE segment: only its end
    /// follows the pen, and on lift that end becomes one new design point,
    /// committed at once (one undo step per segment). A stroke from either
    /// end point of an open spline of the current type extends that spline
    /// from that end (unless the end is picked: then it drags); any other
    /// stroke starts a new one.
    struct SplineStroke {
        /// The spline being extended (nil: a new spline).
        var entityID: UUID?
        /// The design before this stroke; a new spline's is just its start.
        var design: SplineDesign
        /// The stored design entry (the undo `before` of an extension).
        var storedDesign: SplineDesign?
        var startRaw: SIMD2<Double>
        /// Extends from the spline's first point (new points go in front).
        var atStart = false
        /// A new Fit spline's start direction: the way the pen first headed,
        /// once it left the start (the curve leaves its first point along
        /// it, so a straight stroke stays straight and a tilted one bends).
        var startDirection: SIMD2<Double>?
        /// The design index of the end the stroke started on.
        var endIndex: Int { atStart ? 0 : design.points.count - 1 }

        /// The design with the stroke ended at `end`.
        func design(endingAt end: SIMD2<Double>) -> SplineDesign {
            var out = SplineConstruction.adding(end, to: design, atStart: atStart)
            if entityID == nil, let direction = startDirection, let start = design.points.first {
                out.tangents[0] = SplineTangent(direction: direction, inLength: 0,
                                                outLength: simd_length(end - start) / 3, drawn: true)
            }
            return out
        }
    }
    var splineStroke: SplineStroke?
    /// Design points of the spline being drawn (stroke or taps), for the
    /// preview's vertex dots and Control mode's dashed polygon.
    var splinePreviewPoints: [SIMD2<Double>] = []

    var rectangleType: RectangleType = .center
    var rectangleBaseline: (a: SIMD2<Double>, b: SIMD2<Double>)?
    var rectangleIDs = (0..<4).map { _ in UUID() }
    var rectanglePreview: [SketchEntity] = []
    var rectangleBaselineDimension: SketchDimension?
    var hasPendingRectangle: Bool { rectangleBaseline != nil }
    var rectangleInstruction: String {
        if rectangleType == .threePoint {
            return rectangleBaseline == nil ? L("Draw the baseline") : L("Draw the perpendicular height")
        }
        return rectangleType == .center ? L("Draw from center to corner") : L("Draw between opposite corners")
    }

    // MARK: Circle / Ellipse / Polygon

    /// In-progress entity during a sketch drag (rubber band).
    var pendingEntity: SketchEntity?
    /// A chained Arc stays armed after its third-point commit. Pointer/Pencil
    /// hover previews the next chord from the prior endpoint without advancing
    /// the tap state; the next click still owns endpoint two.
    var sketchStrokeStart: SIMD2<Double>?
    /// Where the drag currently is, plane-local. Only the live dimension
    /// readout needs it — a circle's Ø leader swings to follow the finger.
    var sketchStrokeCurrent: SIMD2<Double>?

    /// The snap the pointer is currently latched to, for the on-screen chip.
    /// Cleared when the stroke ends so the chip never outlives the gesture.
    var activeSnap: (kind: SnapKind, point: SIMD2<Double>)?

    /// Named snap under the pointer, ready for the overlay to place: it
    /// tells you WHICH snap caught you ("Endpoint") so a near miss is obvious
    /// before you commit. Grid snaps remain unlabelled to avoid labelling every stroke.
    var activeSnapLabel: (text: String, world: SIMD3<Double>)? {
        guard AppSettings.shared.showSnapHints,
              let snap = activeSnap, let text = snap.kind.label,
              let plane = activeSketch?.plane else { return nil }
        return (text, plane.toWorld(snap.point))
    }

    // MARK: Live dimensions while drawing (spec §1.1)

    /// One live measurement, ready for the overlay to project.
    struct LiveDimensionLabel: Identifiable {
        let id: String
        let text: String
        /// Ends of the dimension line itself.
        let worldLineStart: SIMD3<Double>
        let worldLineEnd: SIMD3<Double>
        /// The points on the geometry the measurement refers to; the witness
        /// lines run from these out to the dimension line.
        let worldWitnessStart: SIMD3<Double>
        let worldWitnessEnd: SIMD3<Double>
        let worldLabel: SIMD3<Double>
        /// Ticks marking where the measurement meets the geometry (diameters).
        let drawsEdgeTicks: Bool
        /// False when the dimension line sits ON the geometry, so the witness
        /// leaders would be zero-length.
        let hasWitnessLines: Bool
        let isArcRadius: Bool
        let isPendingRectangleBaseline: Bool
        let worldArcCenter: SIMD3<Double>?
        let worldArcPoints: [SIMD3<Double>]
    }

    /// Dimensions for the stroke in flight — width/height while dragging a
    /// rectangle, Ø while dragging a circle. Empty when nothing is being drawn,
    /// so the overlay disappears the moment the stroke commits.
    var liveDimensionLabels: [LiveDimensionLabel] {
        guard let sketch = activeSketch else { return [] }
        let entities = pendingEntity.map { [$0] }
            ?? Array(rectanglePreview.prefix(2))
        let unit = AppSettings.shared.unit
        return entities.enumerated().flatMap { index, entity in
            LiveDimensionKit.dimensions(for: entity, towards: sketchStrokeCurrent,
                circleUsesRadius: AppSettings.shared.circularAnnotations == .alwaysRadius).map { d in
                let pendingBaseline = rectangleType == .threePoint
                    && rectangleBaseline != nil && rectanglePreview.count == 1
                return LiveDimensionLabel(
                    id: rectanglePreview.isEmpty ? d.id : "rectangle-\(index)-\(d.id)",
                    text: pendingBaseline ? unit.compactLengthString(fromMM: d.value)
                        : LiveDimensionKit.label(d, unit: unit),
                    worldLineStart: sketch.plane.toWorld(d.lineStart),
                    worldLineEnd: sketch.plane.toWorld(d.lineEnd),
                    worldWitnessStart: sketch.plane.toWorld(d.start),
                    worldWitnessEnd: sketch.plane.toWorld(d.end),
                    worldLabel: sketch.plane.toWorld(d.labelPoint),
                    drawsEdgeTicks: d.kind.drawsEdgeTicks,
                    hasWitnessLines: simd_length(d.offset) > 1e-9,
                    isArcRadius: d.kind == .radius && d.arcCenter != nil,
                    isPendingRectangleBaseline: pendingBaseline,
                    worldArcCenter: d.arcCenter.map(sketch.plane.toWorld),
                    worldArcPoints: d.arcPoints.map(sketch.plane.toWorld))
            }
        }
    }

    // MARK: - Auto-constraint / inference (plan §B, spec §3, contract D)

    /// Live auto-constraint inference settings, persisted across launches via
    /// UserDefaults (saved on every mutation).
    var autoConstrainSettings = AutoConstraintSettings() {
        didSet { saveAutoConstrainSettings() }
    }

    /// Point acquisition must not sneak back in through inference when the
    /// user explicitly disables sketch guidepoints. Other relationships remain independent.
    var effectiveAutoConstrainSettings: AutoConstraintSettings {
        var settings = autoConstrainSettings
        settings.pointSnap = settings.pointSnap && AppSettings.shared.snapToSketchGuidepoints
        return settings
    }

    /// Presents the auto-constrain settings panel (sheet).
    var showConstraintSettings = false

    /// Inference guides to render while the current stroke is drawn (violet
    /// reference lines). Cleared when the stroke ends/cancels.
    var activeGuides: [AutoConstraintEngine.Guide] = []

    /// Constraints inferred for the in-progress stroke; emitted (defensively,
    /// never over-constraining) when the stroke commits.
    var pendingInferredConstraints: [AutoConstraintEngine.Inferred] = []

    static let autoConstrainDefaultsKey = "autoConstrainSettings"

    /// A per-point DOF marker for the active sketch overlay (contract D): blue
    /// hollow = free, green = constrained, blue square = locked.
    struct SketchPointMarker: Identifiable, Sendable {
        var id: String
        var world: SIMD3<Float>
        var state: SketchPointState
        var isRectangleCorner = false
        var isSelected = false
    }

    /// Memoized `sketchPointMarkers`, keyed on the document revision and active
    /// sketch. `@ObservationIgnored` so writing it from the getter never itself
    /// triggers observation. Point states depend only on the sketch, never the
    /// camera — so an orbit/pan (which re-runs the overlay via `cameraEpoch`)
    /// hits this cache instead of re-solving.
    @ObservationIgnored
    private var pointMarkerCache: (changeCount: Int, sketchID: SketchID?, markers: [SketchPointMarker])?

    var sketchPointMarkers: [SketchPointMarker] {
        let cc = session.changeCount
        guard let sketch = activeSketch else {
            pointMarkerCache = nil
            return []
        }
        if let cache = pointMarkerCache, cache.changeCount == cc, cache.sketchID == sketch.id {
            return cache.markers + arcEndMarkers(in: sketch, besides: cache.markers)
        }
        let analysis = SketchSolverBridge.pointStateAnalysis(sketch)
        let states = analysis.points
        let migratedEdges = migratedRectangleEdgeIDs(in: sketch)
        let arcIDs = Set(sketch.entities.compactMap { entity -> UUID? in
            if case .arc(let id, _, _, _, _) = entity { return id }
            return nil
        })
        var out: [SketchPointMarker] = []
        var deferredArcEnds: [SketchPointMarker] = []
        out.reserveCapacity(states.count)
        for (key, state) in states {
            guard let local = localPoint(
                ConstraintRef(entityID: key.entityID, role: key.role), in: sketch
            ) else { continue }
            let w = sketch.plane.toWorld(local)
            let marker = SketchPointMarker(
                id: "\(key.entityID):\(key.role.rawValue)",
                world: SIMD3<Float>(Float(w.x), Float(w.y), Float(w.z)),
                state: state, isRectangleCorner: analysis.rectangleCorners[key.entityID] != nil ||
                    (migratedEdges.contains(key.entityID) && (key.role == .endpointA || key.role == .endpointB))
            )
            if arcIDs.contains(key.entityID) && (key.role == .endpointA || key.role == .endpointB) {
                deferredArcEnds.append(marker)
            } else {
                out.append(marker)
            }
        }
        for marker in deferredArcEnds {
            if out.contains(where: { simd_distance($0.world, marker.world) < 1e-4 }) { continue }
            out.append(marker)
        }
        for case let .rect(id, lo, hi) in sketch.entities {
            guard let corners = analysis.rectangleCorners[id], corners.count == 4 else { continue }
            for (index, local) in [(1, SIMD2(hi.x, lo.y)), (3, SIMD2(lo.x, hi.y))] {
                out.append(SketchPointMarker(id: "\(id):corner\(index)",
                    world: SIMD3<Float>(sketch.plane.toWorld(local)), state: corners[index], isRectangleCorner: true))
            }
        }
        pointMarkerCache = (cc, sketch.id, out)
        return out + arcEndMarkers(in: sketch, besides: out)
    }

    /// `arcEndMarkers`' positions for one document change and sketch.
    @ObservationIgnored
    var arcEndCache: (changeCount: Int, sketchID: SketchID,
                              ends: [(id: UUID, role: PointRole, world: SIMD3<Float>)])?

    /// Rectangle centers are rigid-translation controls, not independent
    /// solver points. Keep them separate from endpoint constraint markers.
    static let rectangleCenterLockOffset: CGFloat = 40
    static let rectangleCenterLockHitSize: CGFloat = 22

    var sketchRectangleCenterLockMarkers: [SketchPointMarker] {
        let releasedCenter = (mode.sketchTool == .circle ||
            (mode.sketchTool == .rect && (rectangleType == .center || rectangleType == .threePoint)))
            && !hasPendingRectangle && pendingEntity == nil
        guard mode.isSketching, mode.sketchTool == nil || releasedCenter,
              editingDimension == nil else { return [] }
        return (sketchRectangleCenterMarkers + sketchCircleCenterMarkers).filter(\.isSelected)
    }

    /// Circle centers remain ordinary solver points. The selected release
    /// control uses the same local Lock action as a rectangle center.
    var selectedCircleCenterID: UUID? {
        guard selectedSketchPoints.count == 1, let point = selectedSketchPoints.first,
              point.role == .center, let sketch = activeSketch,
              case .circle? = sketchEntity(point.entityID, in: sketch) else { return nil }
        return point.entityID
    }

    var sketchCircleCenterMarkers: [SketchPointMarker] {
        guard let sketch = activeSketch else { return [] }
        return sketch.entities.compactMap { entity in
            guard case let .circle(id, center, _) = entity else { return nil }
            let state = sketchPointMarkers.first { $0.id == "\(id):center" }?.state ?? .free
            return SketchPointMarker(id: "\(id):circleCenter",
                world: SIMD3<Float>(sketch.plane.toWorld(center)), state: state,
                isSelected: selectedSketchPoints.contains(.init(entityID: id, role: .center)))
        }
    }

    var sketchRectangleCenterMarkers: [SketchPointMarker] {
        guard let sketch = activeSketch else { return [] }
        return sketch.entities.compactMap { entity in
            let id = entity.id
            let center: SIMD2<Double>
            if case let .rect(_, lo, hi) = entity {
                center = (lo + hi) / 2
            } else if let (a, b) = RectangleConstruction.centerDiagonalReferences(id, in: sketch),
                      let first = localPoint(a, in: sketch), let opposite = localPoint(b, in: sketch) {
                center = (first + opposite) / 2
            } else { return nil }
            let locked = sketch.constraints.contains { constraint in
                constraint.kind == .fixed && constraint.refs.contains {
                    $0.entityID == id && ($0.role == .center || ($0.role == .whole && $0.rectangleEdge == nil))
                }
            }
            return SketchPointMarker(id: "\(id):rectangleCenter",
                world: SIMD3<Float>(sketch.plane.toWorld(center)), state: locked ? .locked : .free,
                isSelected: selectedSketchPoints.contains(.init(entityID: id, role: .center)))
        }
    }

    // MARK: - Sketch element selection + drag-editing

    /// Selected entities of the active sketch (accent highlight; palette
    /// Delete removes them).
    var retainedCircleCenterReadoutID: UUID?
    /// Membership remains a Set for fast rendering checks, while this sidecar
    /// preserves the tap order required by the First/Last anchored-entity
    /// constraint preference.
    var selectedSketchEntityOrder: [UUID] = []
    var itemSelectedSketchID: SketchID?
    var selectedSketchEntityIDs: Set<UUID> = [] {
        didSet {
            reconcileSketchSelectionOrder(added: selectedSketchEntityIDs.subtracting(oldValue))
            if selectedSketchEntityIDs.isEmpty { modelSketchMoveToolArmed = false }
            if !oldValue.isEmpty, selectedSketchEntityIDs.isEmpty { dropCopyIfNothingCopyable() }
            retainedCircleCenterReadoutID = nil
            // A spline point is picked without selecting its spline; only
            // deselecting that spline drops the pick.
            if selectedSplinePoints.contains(where: {
                oldValue.contains($0.entityID) && !selectedSketchEntityIDs.contains($0.entityID)
            }) {
                selectedSplinePoints = []
            }
            if oldValue != selectedSketchEntityIDs {
                itemSelectedSketchID = nil
                temporaryDiameterLabelOffsets.removeAll()
                sketchRadialDrag = nil
                selectedAxisRectangleEdge = nil
            }
        }
    }

    /// A selected model point (endpoint/center) on a sketch entity, addressed
    /// by the role the constraint solver understands (plan §C3).
    struct SketchPointSelection: Hashable, Sendable {
        var entityID: UUID
        var role: PointRole
    }

    /// Points tapped for constraints (endpoints/centers). Independent of
    /// `selectedSketchEntityIDs` so a mixed selection (e.g. a point + a line
    /// for Midpoint) is expressible.
    var selectedSketchPoints: Set<SketchPointSelection> = [] {
        didSet {
            reconcileSketchSelectionOrder(added: Set(selectedSketchPoints.subtracting(oldValue).map(\.entityID)))
            retainedCircleCenterReadoutID = nil
        }
    }

    /// The constraint glyph currently selected (tap-select in the overlay or the
    /// Items panel). Palette/keyboard Delete removes it. Mutually exclusive with
    /// `selectedDimensionID`.
    var selectedConstraintID: UUID?

    /// The dimension currently selected in the Items panel (for delete). The
    /// overlay label tap opens the numeric editor instead, so this is set from
    /// the Items list.
    var selectedDimensionID: UUID?

    /// A drag editing one entity: a control point (endpoint/center/handle)
    /// or the whole body (nil control = translate). The command is pushed on
    /// the first change and amend-coalesced for the rest of the drag.
    struct SketchEntityDrag {
        var sketchID: SketchID
        var control: SketchHitTester.ControlKind?
        var before: SketchEntity
        /// Raw plane point where the drag grabbed the entity (translations).
        var grabPoint: SIMD2<Double>
        /// Pre-drag snapshot of ALL sketch entities. Used by the solve-on-edit
        /// path (plan §C1) as the fixed baseline every frame solves from — and
        /// as the command's undo `before`.
        var baseline: [SketchEntity]
        var showedBlockedNotice = false
        var pushed = false
        /// Structural DOF from the first solved tick; the constraint system
        /// does not change while dragging, so later ticks pass it back and
        /// skip the null-space analysis (most of a large sketch's tick).
        var structuralDOF: Int?
        /// Spline design edits: the design being edited (in step with the
        /// entity) and the stored entry, the undo `before`.
        var splineDesign: SplineDesign?
        var storedSplineDesign: SplineDesign?
        /// Indices of a multi-point drag: all move rigidly with the grabbed one.
        var splineGroup: Set<Int>?
        /// The last pen point and the way it last moved along each axis
        /// (±1): a guide ray points the way the dragged point is heading.
        var lastRaw: SIMD2<Double>?
        var heading = SIMD2<Double>(1, 1)
    }
    var sketchEntityDrag: SketchEntityDrag?

    /// A picked spline design point (control vertex or fit point).
    struct SplinePointSelection: Hashable {
        var entityID: UUID
        var index: Int
    }
    /// The picked design points, all of one spline. They stay picked until a
    /// new drawing stroke, a tap elsewhere, undo/redo or leaving the sketch.
    /// Reads drop picks whose spline is gone (trim, split, delete) or whose
    /// design no longer has that point, so stale picks never resurface.
    var selectedSplinePoints: Set<SplinePointSelection> {
        get {
            guard !storedSplinePoints.isEmpty else { return [] }
            return storedSplinePoints.filter { pick in
                session.document.sketches.contains { sketch in
                    guard let design = sketch.splineDesign(for: pick.entityID) else { return false }
                    return pick.index < design.points.count
                }
            }
        }
        set { storedSplinePoints = newValue }
    }
    private var storedSplinePoints: Set<SplinePointSelection> = []
    /// The single picked point; a fit spline shows its tangent handle.
    var selectedSplinePoint: SplinePointSelection? {
        selectedSplinePoints.count == 1 ? selectedSplinePoints.first : nil
    }

    /// Per-stroke heading (±1 per axis) and last raw point for the axis
    /// guides of a drawing stroke or a Three-Point height preview.
    var strokeGuideHeading = SIMD2<Double>(1, 1)
    var strokeGuideLastRaw: SIMD2<Double>?

    /// Picked design points.
    nonisolated static let splinePickColor = SIMD4<Float>(1.0, 0.60, 0.0, 1)
    /// A tangent handle the curve sets itself (no override).
    nonisolated static let splineHandleAutoColor = SIMD4<Float>(0.68, 0.38, 0.98, 1)
    /// A tangent handle the user set (an override).
    nonisolated static let splineHandleSetColor = SIMD4<Float>(0.30, 0.82, 0.30, 1)
    /// The soft disc behind picked points and tangent knobs.
    nonisolated static let splineHaloColor = SIMD4<Float>(1.0, 0.60, 0.0, 0.35)

    // MARK: Spline point badge

    /// The badge under a single picked fit point whose arms can turn
    /// independently: where it sits, and whether the point is sharp.
    struct SplinePointBadge: Equatable {
        var world: SIMD3<Double>
        var isSharp: Bool
    }

    /// The picked point's sketch, design and index, while its design points
    /// are editable (sketching with the select or Spline tool, or a selected
    /// spline outside sketch mode).
    var pickedSplinePointContext: (sketch: Sketch, entity: SketchEntity, design: SplineDesign, index: Int)? {
        guard let pick = selectedSplinePoint, splineStroke == nil, sketchEntityDrag == nil else { return nil }
        let sketch: Sketch?
        if mode.isSketching {
            sketch = activeSketch
        } else {
            sketch = modelSplineEditSketch
        }
        guard let sketch, let found = editableSplineDesigns(in: sketch)
            .first(where: { $0.entity.id == pick.entityID }),
              found.design.points.indices.contains(pick.index) else { return nil }
        return (sketch, found.entity, found.design, pick.index)
    }

    var splinePointBadge: SplinePointBadge? {
        guard let context = pickedSplinePointContext,
              SplineConstruction.canToggleSharp(context.design, at: context.index) else { return nil }
        return SplinePointBadge(
            world: context.sketch.plane.toWorld(context.design.points[context.index]),
            isSharp: context.design.tangents[context.index]?.isSharp ?? false)
    }

    // MARK: Spline design editing outside sketch mode

    /// The sketch holding a selected spline with a design while the editor
    /// is idle: its design points show and can be picked and dragged.
    var modelSplineEditSketch: Sketch? {
        guard mode == .idle, !selectedSketchEntityIDs.isEmpty else { return nil }
        return session.document.sketches.first { sketch in
            !sketch.isHidden && sketch.entities.contains {
                selectedSketchEntityIDs.contains($0.id) && sketch.splineDesign(for: $0.id) != nil
            }
        }
    }

    /// Screen-sized acquisition targets at the current camera scale. Only a
    /// numerical epsilon floor remains; model-unit floors swallow short edges.
    var worldPerPoint: Double { cameraControl?.worldUnitsPerPoint ?? 0.01 }
    var sketchSnapTolerance: Double {
        SnapEngine.screenPointTolerance(worldUnitsPerPoint: worldPerPoint)
    }
    var controlPointTolerance: Double {
        SketchHitTester.screenControlPointTolerance(worldUnitsPerPoint: worldPerPoint)
    }
    var modelSketchPickTolerance: Double {
        SketchHitTester.screenPickTolerance(worldUnitsPerPoint: worldPerPoint)
    }
    var entityPickTolerance: Double {
        SketchHitTester.screenPickTolerance(worldUnitsPerPoint: worldPerPoint)
    }

    var selectedSingleRadialEntity: SketchEntity? {
        guard mode.isSketching, sketchToolKeepsSelectionHandles,
              selectedSketchEntityIDs.count == 1,
              let entity = activeSketch?.entities.first(where: { selectedSketchEntityIDs.contains($0.id) }) else { return nil }
        switch entity {
        case .arc, .circle: return entity
        default: return nil
        }
    }

    var selectedAxisRectangleEdge: (id: UUID, index: Int)?
    /// A tapped corner of an axis-aligned rectangle (`.rect`): corners are
    /// not solver points of their own, so they get their own selection.
    /// Meaningful only while nothing else is selected.
    var selectedRectangleCorner: (id: UUID, index: Int)?

    /// Orange marker for the selected `.rect` corner.
    var selectedRectangleCornerMarker: SketchPointMarker? {
        guard let sketch = activeSketch, let local = selectedRectangleCornerPoint(in: sketch)
        else { return nil }
        return SketchPointMarker(id: "selectedRectCorner",
            world: SIMD3<Float>(sketch.plane.toWorld(local)), state: .free,
            isRectangleCorner: true, isSelected: true)
    }

    /// A Pen drag on the selected rectangle edge: resizes that side along its
    /// normal, the same as dragging the edge's arrow.
    var rectangleEdgeStroke: (grab: SIMD2<Double>, normal: SIMD2<Double>)?

    /// The current sketch selection was picked by a tap (or a drag on a
    /// pick), not left behind by drawing a shape. Picked geometry is
    /// orange and shows its handles even with a drawing tool armed; a
    /// freshly drawn shape stays blue.
    var sketchSelectionPicked = false

    /// No tool armed, or a drawing tool with a picked selection: the
    /// selection's resize handles show.
    var sketchToolKeepsSelectionHandles: Bool {
        mode.sketchTool == nil || (Self.isShapeDrawingTool(mode.sketchTool) && sketchSelectionPicked)
    }

    /// A drawing tool is part-way through placing a shape by taps (a line
    /// chain, an arc, a spline, a three-point rectangle, a centre waiting for
    /// its second tap): the next tap belongs to that shape.
    var sketchTapPlacementPending: Bool {
        chainAnchor != nil
            || hasPendingRectangle
    }

    var rectangleHandleGeometry: (a: SIMD2<Double>, b: SIMD2<Double>, normal: SIMD2<Double>)? {
        guard mode.isSketching, sketchToolKeepsSelectionHandles, selectedSketchPoints.isEmpty,
              let sketch = activeSketch else { return nil }
        if let pick = selectedAxisRectangleEdge, selectedSketchEntityIDs == [pick.id],
           let entity = sketch.entities.first(where: { $0.id == pick.id }) {
            return RectangleConstruction.axisEdge(entity, index: pick.index)
        }
        guard let edge = selectedRectangleEdge, case let .line(_, a, b) = edge,
              let loop = RectangleConstruction.dimensionEdges(containing: edge.id, in: sketch),
              let index = loop.firstIndex(of: edge.id),
              let opposite = sketch.entities.first(where: { $0.id == loop[(index + 2) % 4] }),
              case let .line(_, c, d) = opposite else { return nil }
        return (a, b, simd_normalize((a + b - c - d) / 2))
    }

    var selectedRectangleEdge: SketchEntity? {
        guard mode.isSketching, sketchToolKeepsSelectionHandles,
              selectedSketchEntityIDs.count == 1, let sketch = activeSketch,
              let entity = sketch.entities.first(where: { selectedSketchEntityIDs.contains($0.id) }),
              case .line = entity,
              RectangleConstruction.dimensionEdges(containing: entity.id, in: sketch) != nil
        else { return nil }
        return entity
    }

    var hasContextualSketchHandle: Bool {
        selectedSingleRadialEntity != nil || rectangleHandleGeometry != nil
    }

    struct RectangleEdgeDrag {
        var sketch: Sketch
        var edge: SketchEntity
        var oppositeID: UUID
        var axisEdge: Int? = nil
        var normal: SIMD2<Double>
        var pushed = false
        var showedBlockedNotice = false
    }
    var rectangleEdgeDrag: RectangleEdgeDrag?

    var selectedSingleArc: SketchEntity? {
        guard case .arc? = selectedSingleRadialEntity else { return nil }
        return selectedSingleRadialEntity
    }

    struct SketchRadialDragState {
        var sketch: Sketch
        var entityID: UUID
        var radius: Double
        var pushed = false
        var showedBlockedNotice = false
    }
    var sketchRadialDrag: SketchRadialDragState?

    enum SketchGizmoDragKind { case move, rotate }

    /// A pen drag that moves the selected entities (or rotates a migrated
    /// rectangle by its corner). One command per drag (perform once, then amend-coalesce).
    struct SketchGizmoDrag {
        var kind: SketchGizmoDragKind
        var sketchID: SketchID
        /// Entities when the drag began (transform baseline).
        var originals: [SketchEntity]
        var baselineSketch: Sketch
        var pivot: SIMD2<Double>
        var grabPoint: SIMD2<Double>
        var pushed = false
        var showedBlockedNotice = false
        var undoEntities: [SketchEntity]?
        var replacementBefore: Sketch?
        var directRectangleCorner = false
    }
    var sketchGizmoDrag: SketchGizmoDrag?

    // MARK: - Construction axes (spec §6.2)

    /// One reference the Add Axis tool has picked, already in WORLD space.
    ///
    /// The axis construction is *derived* from the accumulated picks rather
    /// than chosen from a type menu first. That is the manual's own adaptive
    /// route — "pre-select an element that will be used to define the axis,
    /// then select Add Axis" — and it collapses four separate tools into one
    /// gesture: tap an edge, a round face, or one/two flat faces.
    nonisolated enum AxisPick: Equatable {
        case edge(start: SIMD3<Double>, end: SIMD3<Double>)
        case planarFace(origin: SIMD3<Double>, normal: SIMD3<Double>)
        case cylindrical(origin: SIMD3<Double>, direction: SIMD3<Double>, length: Double)
        /// A point (a notable point, or where the tap met a surface) — only
        /// the explicit Through 2 Points construction asks for these.
        case point(SIMD3<Double>)
    }

    var axisPicks: [AxisPick] = [] {
        didSet { syncLockedOriginTileSide() }
    }

    /// Where each of `axisPicks` came from, in step with it.
    var axisPickSources: [ConstructionSource] = []

    /// How many mesh edge runs or chains the construction tools walked:
    /// once per chain near a tap, never once per facet.
    var constructionChainWalks = 0

    /// Which Construct ▸ Axis entry is armed. Switching it clears the picks:
    /// a tap means something different under each construction.
    var axisConstruction: AxisConstruction = .automatic {
        didSet {
            guard oldValue != axisConstruction else { return }
            axisLengthOverride = nil
            clearAxisPicks()
            syncLockedOriginTileSide()
        }
    }

    /// The slot the next axis tap fills; nil when every slot is filled, and
    /// always for automatic, which takes whatever is tapped.
    var axisNextSlot: ConstructionPickKind? {
        guard var open = axisConstruction.slots else { return nil }
        for pick in axisPicks {
            if let filled = open.firstIndex(of: pick.kind) { open.remove(at: filled) }
        }
        return open.first
    }

    /// Camera side locked when origin plane pickers first appear so they stay
    /// in that octant while the camera orbits until dismissed.
    var lockedOriginTileSide: SIMD3<Double>?

    /// Whether any tool currently displays the origin plane previews.
    var originTilesShown: Bool {
        switch mode {
        case .pickingSketchPlane, .pickingSplitCutter, .pickingSectionPlane,
             .pickingImagePlane, .pickingMirrorPlane, .editingMirrorStep:
            return true
        case .pickingMirrorSource:
            return armedMirrorTool?.hasTargets == true
        case .pickingPlaneReferences, .pickingAxisReferences:
            return originTilesActive
                || planePickSources.contains { if case .originPlane = $0 { return true }; return false }
                || axisPickSources.contains { if case .originPlane = $0 { return true }; return false }
        default:
            return false
        }
    }

    func syncLockedOriginTileSide() {
        if originTilesShown {
            if lockedOriginTileSide == nil {
                lockedOriginTileSide = cameraControl?.cameraSide ?? PlanePicking.isometricSide
            }
        } else {
            lockedOriginTileSide = nil
        }
    }

    /// Whether the origin tiles are drawn and can be picked: while the
    /// plane or axis tool's next tap may pick a face, and while it may
    /// still switch or remove a picked tile. Never in automatic axis, which
    /// draws no tiles.
    var originTilesActive: Bool {
        let slots: [ConstructionPickKind]
        let filled: Int
        switch mode {
        case .pickingPlaneReferences:
            guard planeConstruction.slots.contains(.face) else { return false }
            if planeConstruction.fillsInAnyOrder {
                if planePicks.isEmpty || planeNextSlot == .face { return true }
                // The face is picked. Parallel to Face at Point's taps now
                // move the point; Through Edge at Angle's switch the face,
                // to another origin plane only when it is one.
                guard planeConstruction == .throughEdgeAtAngle, let face = planePickIndex(.face),
                      case .originPlane = planePickSources[face] else { return false }
                return true
            }
            slots = planeConstruction.slots
            filled = planePicks.count
        case .pickingAxisReferences:
            if axisConstruction == .perpendicularToFaceAtPoint {
                // Until the face is picked, and to switch an origin plane.
                guard let face = axisPickIndex(.face) else { return true }
                if case .originPlane = axisPickSources[face] { return true }
                return false
            }
            guard let axisSlots = axisConstruction.slots else { return false }
            slots = axisSlots
            filled = axisPicks.count
        default:
            return false
        }
        return filled < slots.count ? slots[filled] == .face : slots.contains(.face)
    }

    /// The axis length typed or stepped in the options; nil uses the
    /// suggested one. Never affects the math, only how long the line is.
    var axisLengthOverride: Double? {
        didSet { if oldValue != axisLengthOverride { recomputeAxisPreview() } }
    }

    /// The length to suggest when the picks give none, scaled to the model.
    var axisDisplayLength: Double = 100

    var pendingAxisPreview: ConstructionAxis?

    /// Names what Automatic's picks resolve to, for the bar.
    var axisConstructionLabel: String {
        switch axisPicks.count {
        case 0: return L("Tap an edge or face")
        case 1:
            switch axisPicks[0] {
            case .edge: return L("Along Edge")
            case .cylindrical: return L("Axis of Cylinder/Cone")
            case .planarFace: return L("Perpendicular to Face")
            case .point: return L("Tap a second point")
            }
        default:
            if case .planarFace = axisPicks[0], case .planarFace = axisPicks[1] {
                return L("Through 2 Planes")
            }
            return L("Tap an edge or face")
        }
    }

    var canCommitAxis: Bool { pendingAxisPreview != nil }

    /// What the bar says: what the next tap does, or, once every pick is
    /// in, whether it worked and what can still be done.
    var axisToolPrompt: String {
        let needed = axisConstruction.pickCount
        switch axisConstruction {
        case .automatic:
            switch axisPicks.count {
            case 0: return L("Tap an edge or face")
            case 1:
                if case .planarFace = axisPicks[0] { return L("Tap another flat face for the line where they meet") }
                return L("Tap it again to remove it")
            default:
                return pendingAxisPreview == nil ? L("These references don't define an axis")
                                                 : L("Tap a pick again to remove it")
            }
        case .perpendicularToFaceAtPoint:
            switch (axisPickIndex(.face), axisPickIndex(.point)) {
            case (nil, nil): return L("Tap a flat face where the axis goes")
            case (nil, _?): return L("Tap a flat face for the axis's direction")
            case (_?, nil): return L("Tap where the axis goes")
            case (_?, _?): return L("Drag the point, or tap a snap point")
            }
        default:
            break
        }
        if let next = axisNextSlot {
            let what: String
            switch axisConstruction {
            case .twoPoints: what = L("Tap a corner, the middle of an edge, or a sketch point")
            case .twoPlanes: what = next.prompt
            case .cylinder: what = L("Tap a round face")
            default: what = next.prompt
            }
            return needed > 1 ? L("\(what) (\(axisPicks.count + 1) of \(needed))") : what
        }
        if axisConstruction == .twoPoints {
            if case let .point(a)? = axisPicks.first, case let .point(b)? = axisPicks.last,
               simd_length(a - b) < 1e-9 {
                return L("The two points are in the same place")
            }
            return pendingAxisPreview == nil ? L("These points don't define an axis") : L("Drag a point to move it")
        }
        return pendingAxisPreview == nil ? L("These references don't define an axis") : axisConstruction.title
    }

    // MARK: - Construction planes (spec §6.1)

    /// Which Construct ▸ Plane entry is armed. Switching clears the picks.
    var planeConstruction: PlaneConstruction = .offset {
        didSet {
            guard oldValue != planeConstruction else { return }
            clearPlanePicks()
            syncLockedOriginTileSide()
        }
    }

    /// The references picked so far, in slot order (a slot may still be
    /// empty before a filled one where `fillsInAnyOrder`).
    var planePicks: [ConstructionPick] = [] {
        didSet { syncLockedOriginTileSide() }
    }

    /// Where each of `planePicks` came from, in step with it.
    var planePickSources: [ConstructionSource] = []

    /// Offset Plane's picked face or plane: where the new plane is anchored
    /// (not the tapped point), how big it is drawn, and what to highlight.
    /// Kept in step with `planePicks`.
    var planeOffsetReference: PlaneOffsetReference?

    /// Offset Plane's arrow drag: the grab's parameter on the normal (nil
    /// head-on) and the distance when it began (nil when not dragging).
    var planeOffsetDragAnchor: Float?
    var planeOffsetDragStart: Double?

    /// Plane Through Edge at Angle: the reference face came with the edge,
    /// not from a tap, so another edge brings its own.
    var planeFaceIsAutomatic = false

    /// A construction tool whose point takes any spot (Plane Parallel to
    /// Face at Point): the picked face and the face under the point, with
    /// the points on each the point snaps to.
    var constructionFaceHost: ConstructionPointHost?
    var constructionPointHost: ConstructionPointHost?

    /// A construction tool whose points take only snap points: the face,
    /// edge or curve last tapped or dragged over, with its snap points shown.
    var constructionHint: ConstructionHint?

    /// A construction point's drag, while one is on.
    var constructionPointDrag: ConstructionPointDrag?

    /// Plane Through Edge at Angle's ring drag, and its pill as a field.
    var planeAngleDrag: RevolveRingDrag?
    var editingPlaneAngle = false

    /// The size chosen in the options; nil draws the plane at the size the
    /// model (or Offset Plane's reference) suggests.
    var planeSizeOverride: Double? {
        didSet { if oldValue != planeSizeOverride { recomputePlanePreview() } }
    }

    /// Offset Plane's distance along the face normal (signed).
    var planeOffsetDistance: Double = 10 {
        didSet { if oldValue != planeOffsetDistance { recomputePlanePreview() } }
    }

    /// Plane Through Edge at Angle's turn about the edge, in degrees.
    var planeAngleDegrees: Double = EditorViewModel.defaultPlaneAngle {
        didSet { if oldValue != planeAngleDegrees { recomputePlanePreview() } }
    }

    /// Plane on Curve at Point's position along the curve, 0…1 by length.
    /// Set from the tap, then adjustable in the bar.
    var planeCurveFraction: Double = 0.5 {
        didSet { if oldValue != planeCurveFraction { recomputePlanePreview() } }
    }

    var pendingPlanePreview: ConstructionPlane?

    /// Edge of the drawn tile; scaled to the model like the axis length.
    var planeDisplaySize: Double = 100

    /// The slot the next tap fills, or nil when every slot is filled.
    var planeNextSlot: ConstructionPickKind? {
        var open = planeConstruction.slots
        for pick in planePicks {
            if let filled = open.firstIndex(of: pick.kind) { open.remove(at: filled) }
        }
        return open.first
    }

    /// What the bar says: the next thing to tap (with a count when the
    /// construction needs several), or — once filled — whether it worked.
    var planeToolPrompt: String {
        let slots = planeConstruction.slots
        if let next = planeNextSlot {
            if planeConstruction == .throughEdgeAtAngle, planePicks.isEmpty {
                return L("Tap a straight edge, or a flat face to measure from")
            }
            return slots.count > 1
                ? L("\(next.prompt) (\(planePicks.count + 1) of \(slots.count))")
                : next.prompt
        }
        if pendingPlanePreview == nil { return L("These references don't define a plane") }
        if planeConstruction == .offset, planeOffsetReference != nil {
            return L("Drag the arrow, or type a distance")
        }
        switch planeConstruction {
        case .throughEdgeAtAngle: return L("Drag the arrow, or type an angle")
        case .parallelToFaceAtPoint, .onCurveAtPoint, .perpendicularToEdgeAtPoint:
            return L("Drag the point, or tap a new spot")
        case .threePoints: return L("Drag a point to move it")
        default: return planeConstruction.title
        }
    }

    var canCommitPlane: Bool {
        guard pendingPlanePreview != nil else { return false }
        // An offset of nothing is the reference itself.
        return planeConstruction != .offset || abs(planeOffsetDistance) >= 1e-4
    }

    /// World points the plane tool draws a marker at: point picks, and
    /// where the plane sits on a curve. Faces and edges are highlighted
    /// whole; where on them the tap fell means nothing.
    var planePickMarkers: [SIMD3<Double>] {
        planePicks.compactMap {
            switch $0 {
            case let .point(p): return p
            case .face, .edge: return nil
            case let .curve(points, at): return Self.point(along: points, fraction: planeCurveFraction) ?? at
            }
        }
    }

    // MARK: - Offset Edge (sketch, spec §1.9)

    /// Single vs Chain, mirroring the manual's Offset Edge **Type** menu.
    /// Chain is the default: one tap on an edge takes its whole connected
    /// chain. Changing it re-expands the existing picks rather than clearing
    /// them, so flipping the type after picking does the obvious thing.
    var sketchOffsetType: SketchOffsetType = .chain {
        didSet {
            guard oldValue != sketchOffsetType else { return }
            // The expansion changed: re-plant the arrow on the new source
            // (from the original tap, else the midpoint) as well as the preview.
            setSketchOffsetSource(sketchOffsetSeedIDs, near: sketchOffsetTapPoint)
        }
    }

    /// Where the user tapped to pick the source (nil for a preselection):
    /// the arrow is re-planted from here when the offset type changes.
    var sketchOffsetTapPoint: SIMD2<Double>?

    /// Signed offset distance. Negative offsets inward on a closed profile;
    /// on an open chain the sign picks the side (see `SketchOffset`).
    var sketchOffsetDistance: Double = 1 {
        didSet { if oldValue != sketchOffsetDistance { recomputeSketchOffsetPreview() } }
    }

    /// The entities the user tapped. Expanded through `sketchOffsetType` at
    /// preview time — storing the SEEDS (not the expansion) is what lets the
    /// type flip re-derive without a re-pick.
    var sketchOffsetSeedIDs: Set<UUID> = []

    /// Live result of offsetting the current selection; rendered in place of
    /// nothing (it is new geometry, so it never hides the source).
    var sketchOffsetPreview: [SketchEntity] = []

    /// The distance arrow: where it sits on the source and which way a
    /// positive distance moves the offset (sketch-local). Nil with no source.
    var sketchOffsetHandle: SketchOffsetHandle.Placement?

    /// The kernel produced nothing at the current distance (e.g. too far
    /// inward): the preview is hidden and the arrow turns red.
    var sketchOffsetFailed = false

    /// An arrow drag in progress: the distance it started at and the grab.
    var sketchOffsetDrag: (start: Double, grab: SIMD2<Double>, noticed: Bool)?

    /// Bumped when the arrow's value label is tapped; the offset bar focuses
    /// its distance field on change.
    var sketchOffsetEntryRequest = 0

    /// Entities the current picks resolve to, in sketch order.
    var sketchOffsetSourceEntities: [SketchEntity] {
        guard let sketch = activeSketch else { return [] }
        return SketchOffset.entitiesToOffset(
            seedIDs: sketchOffsetSeedIDs, type: sketchOffsetType, in: sketch.entities
        )
    }

    var hasSketchOffsetSource: Bool { !sketchOffsetSeedIDs.isEmpty }

    /// Done is live only once a pick actually produces geometry — a distance
    /// that collapses the source (a rect shrunk past its midlines) yields an
    /// empty preview, and committing it would be a silent no-op.
    var canCommitSketchOffset: Bool { !sketchOffsetPreview.isEmpty }

    /// The arrow's tip (on the offset curve) in world space, its unit
    /// direction in world space, and the signed-distance label.
    var sketchOffsetHandleWorld: (tip: SIMD3<Double>, anchor: SIMD3<Double>,
                                  direction: SIMD3<Double>, label: String, failed: Bool)? {
        guard case .sketching(_, .offset) = mode, let sketch = activeSketch,
              let handle = sketchOffsetHandle else { return nil }
        let plane = sketch.plane
        let tip = plane.toWorld(handle.tip(distance: sketchOffsetDistance))
        let anchor = plane.toWorld(handle.anchor)
        let direction = plane.toWorld(handle.anchor + handle.normal) - anchor
        let label = AppSettings.shared.unit.compactLengthString(fromMM: sketchOffsetDistance)
        return (tip, anchor, simd_normalize(direction), label, sketchOffsetFailed)
    }

    /// Sketch-local tolerance for grabbing the arrow (a generous control).
    var sketchOffsetHandleTolerance: Double { controlPointTolerance * 2 }

    var isDraggingSketchOffsetHandle: Bool { sketchOffsetDrag != nil }

    /// Polygon tool: number of sides for the next placement (NumericInputBar).
    var polygonSides: Int = 6

    var lineArcMode: LineArcMode = .automatic
    var lineArcInstruction: String { lineArcMode.instruction }
    var strokeRawSamples: [SIMD2<Double>] = []
    var strokeTangentAnchor: LineArcConstruction.TangentAnchor?
    /// A free arc stroke's start tangent: the pen's initial heading, frozen
    /// once found so the arc only ever re-aims its end at the pen.
    var strokeFrozenTangent: SIMD2<Double>?
    var automaticStrokeDrawsArc = false
    var lastShakeToggleSampleCount = 0

    /// Line chaining: the endpoint of the last committed line; the next line
    /// stroke starting within snap tolerance pre-anchors exactly there.
    var chainAnchor: SIMD2<Double>?
    /// Creation-only sizing intent; Escape/tool changes clear it with the chain.
    var freshLineSizingID: UUID?
    /// First point of the chain — a stroke closing onto it ends the chain.
    var chainStart: SIMD2<Double>?
    /// The chain's first segment, so `chainStart` can be re-read from the
    /// SOLVED sketch (see `refreshChainAnchors`).
    var chainStartEntityID: UUID?
    /// True while a hover shows the snap the next line would start on.
    var lineSnapHoverActive = false

    /// Hardware Return accepts the default/current third-point shape without
    /// requiring a canvas tap. Arc stays armed and chains from
    /// the accepted endpoint, so this is the same commit path as a third tap.

    /// Register the sketch-level Escape only in a settled, unselected state.
    /// Tool input and contextual operations own Escape ahead of this fallback.
    var canExitSketchWithEscape: Bool {
        mode.isSketching && mode.sketchTool == nil && editingDimension == nil &&
        pendingSymbolID == nil &&
        selectedSketchEntityIDs.isEmpty && selectedSketchPoints.isEmpty &&
        selectedConstraintID == nil && selectedDimensionID == nil
    }

    /// The viewport's last reported pointer/Pencil hover, nil once it leaves.
    var hoverRay: Ray?

    /// While the three origin rectangles are up: the one under the pointer.
    /// The grid follows it (spec §2.3, "grid auto-follows the hovered plane").
    var hoveredSketchTile: SketchPlane?

    /// The active sketch while in sketching mode.
    var activeSketch: Sketch? {
        guard case .sketching(let id, _) = mode else { return nil }
        return session.document.sketches.first { $0.id == id }
    }

    /// Definition state of the active sketch for the status chip (plan §C4):
    /// remaining structural DOF and whether the sketch is fully defined
    /// (0 DOF). `nil` when not sketching or the sketch has no geometry yet.
    var sketchDefinitionStatus: (dof: Int, fullyDefined: Bool)? {
        guard let sketch = activeSketch, !sketch.entities.isEmpty,
              let report = sketchDefinitionReport(for: sketch) else { return nil }
        return (report.dof, report.dof == 0)
    }

    // MARK: - Definition state (memoised, solved off the main thread)

    /// Sketch colours by definition state (plan §C4): GREEN fully defined,
    /// BLUE under-defined. Static so tests can name them.
    static let definedSketchColor = SIMD4<Float>(0.20, 0.70, 0.35, 1)
    static let underDefinedSketchColor = SIMD4<Float>(0.22, 0.44, 0.82, 1)
    /// Selected closed sketch profile fill: a less saturated, translucent amber
    /// coherent with the vivid amber `(1.0, 0.60, 0.0, 1)` used for selected sketch lines.
    static let selectedProfileFillColor = SIMD4<Float>(0.96, 0.68, 0.28, 0.38)

    /// The solver behind `sketchDefinitionReport` — a test seam (count the
    /// calls, return canned states). Runs on a background thread.
    @ObservationIgnored var definitionSolver: @Sendable (Sketch) -> SketchSolverBridge.DefinitionReport =
        SketchSolverBridge.definitionReport

    /// Bumped on the main actor when a background definition solve lands, so
    /// every view that read a stale or missing report re-evaluates.
    var sketchDefinitionEpoch = 0

    @ObservationIgnored var definitionMemo:
        (sketch: Sketch, report: SketchSolverBridge.DefinitionReport)?
    @ObservationIgnored var definitionInFlight: Sketch?
    @ObservationIgnored var definitionPending: Sketch?

    /// True while the active sketch's constraint system is CONFLICTING — the
    /// solver could not satisfy every constraint/dimension simultaneously, so
    /// drags spring back instead of writing the solver's compromise into the
    /// document (review R2-3). Set/cleared by the solved drag path; shown as
    /// a red chip in the sketch pill.
    var sketchSolveConflict = false

    /// Stage-2 conflict attribution: WHICH constraints/dimensions the solver
    /// could not satisfy (every member of the clashing cluster — two dueling
    /// lengths both light up). Computed when a drag first detects the
    /// conflict, cleared with `sketchSolveConflict`; the glyph and dimension
    /// overlays paint these red.
    var sketchConflictAttribution = SketchSolverBridge.ConflictAttribution()

    var isPickingSketchPlane: Bool {
        if case .pickingSketchPlane = mode { return true }
        return false
    }

    /// What lies under a tap or the pointer, as somewhere to sketch.
    enum SketchTarget {
        case plane(SketchPlane)
        /// A body with no flat face there (a curved wall).
        case refused
        case nothing
    }

    /// Degrees off head-on past which a sketch plane is too edge-on to draw on.
    static let grazingSketchAngle: Double = 80

    /// A new entry with no geometry is a drawing context, not an Items row.
    /// Undo may empty it again; retain its document/history identity underneath.
    /// Persisted empty sketches are not provisional and remain discoverable.
    var itemSketches: [Sketch] {
        guard let provisional = provisionalSketch else { return session.document.sketches }
        return session.document.sketches.filter { sketch in
            sketch.id != provisional.id || !sketch.entities.isEmpty ||
                !sketch.constraints.isEmpty || !sketch.dimensions.isEmpty
        }
    }

    /// Set by `beginSketch` when it creates a brand-new sketch row: the id
    /// plus the undo depth at creation, consumed by `removeSketchIfEmpty`.
    var provisionalSketch: (id: SketchID, undoDepth: Int)?

    @ObservationIgnored
    var distantSnapCache: (key: FaceSnapCacheKey, geometry: DistantSnapGeometry)?

    struct FaceSnapCacheKey: Equatable {
        let plane: SketchPlane
        let revision: Int
        let meshRevision: UInt64
    }
    var faceSnapCache: (key: FaceSnapCacheKey, loops: [[SIMD2<Double>]])?

    // MARK: - Arc math (chord + sagitta → SketchEntity.arc)

    // MARK: - Auto-constraint emission on commit (plan §B)

    // MARK: - Text tool (plan §B7, spec §1.12 v1)

    /// Plane-local baseline point for the pending text placement; non-nil
    /// presents the text dialog (set by a tap with the Text tool active).
    var textPlacement: SIMD2<Double>?

    // MARK: - Project (plan §B8, spec §1.13 v1: unlinked body → sketch plane)

    // MARK: - Symbols (plan §B16, spec §1.16)

    /// Presents the Make Symbol name prompt (palette button; alert lives in
    /// EditorView).
    var showMakeSymbolPrompt = false

    /// Armed Insert Symbol: while non-nil, each sketch tap stamps an instance
    /// of this symbol at the tapped plane point until Done/Esc exits.
    var pendingSymbolID: SymbolID?

    var pendingSymbol: Symbol? {
        guard let id = pendingSymbolID else { return nil }
        return session.document.symbols.first { $0.id == id }
    }

    var canMakeSymbol: Bool {
        mode.isSketching && !selectedSketchEntityIDs.isEmpty
    }

    // MARK: - Sketch constraints (plan §C3, spec §3.2)

    /// Residual-norm ceiling above which a proposed constraint/dimension is
    /// treated as conflicting (over-constrained) and refused. Geometry is in
    /// millimetres, so an unsatisfiable residual is order-of-magnitude the
    /// geometry size; anything above this fine tolerance is a genuine conflict.
    nonisolated static let overConstraintTolerance = 1e-3

    /// Selected sketch entities of the given kind (helpers for the adaptive
    /// constraint menu). Lines feed direction constraints; circle/arc/polygon
    /// (entities the solver gives a radius variable) feed concentric/radius/
    /// tangent.
    var selectedSketchEntities: [SketchEntity] {
        guard let sketch = activeSketch else { return [] }
        let byID = Dictionary(uniqueKeysWithValues: sketch.entities.map { ($0.id, $0) })
        let ordered = selectedSketchEntityOrder.compactMap { id in
            selectedSketchEntityIDs.contains(id) ? byID[id] : nil
        }
        let known = Set(ordered.map(\.id))
        return ordered + sketch.entities.filter {
            selectedSketchEntityIDs.contains($0.id) && !known.contains($0.id)
        }
    }

    var selectedLineEntities: [SketchEntity] {
        selectedSketchEntities.filter { if case .line = $0 { return true }; return false }
    }

    private var selectedRectEntities: [SketchEntity] {
        selectedSketchEntities.filter { if case .rect = $0 { return true }; return false }
    }

    var selectedRadiusEntities: [SketchEntity] {
        selectedSketchEntities.filter {
            switch $0 {
            case .circle, .arc, .polygon: return true
            default: return false
            }
        }
    }

    /// Adaptive enablement: a constraint is offered
    /// only when the current selection supports it.
    // MARK: - Sketch plane (spec §2.4)

    // MARK: - Sketch menu (sketch rail ▸ Sketch button)

    /// The other visible sketches sharing the active sketch's plane: the
    /// Sketch button's badge, and what Merge Sketches folds in.
    var otherSketchesOnActivePlane: [Sketch] {
        guard let sketch = activeSketch else { return [] }
        return Self.visibleSketches(onPlane: sketch.plane, in: session.document.sketches)
            .filter { $0.id != sketch.id }
    }

    /// Sketch ▸ Rename: shows the name prompt for the active sketch.
    var showRenameSketchPrompt = false

    /// Sketch ▸ Move to Plane: waiting for a tap on a flat face, a
    /// construction plane or the ground to re-host the active sketch on.
    var isPickingSketchHostPlane = false

    /// Two similar entities retain their operands while the user chooses an axis.
    /// This is transient interaction state, never document geometry or history.
    var pendingSymmetryEntityIDs: [UUID] = []
    var isPickingSymmetryAxis: Bool { !pendingSymmetryEntityIDs.isEmpty }

    var selectedSymmetryEntities: [UUID] {
        guard selectedSketchEntityIDs.count == 2, let sketch = activeSketch else { return [] }
        let ids = selectedSketchEntityOrder.filter { selectedSketchEntityIDs.contains($0) }
        guard ids.count == 2,
              let first = sketch.entities.first(where: { $0.id == ids[0] }),
              let second = sketch.entities.first(where: { $0.id == ids[1] }) else { return [] }
        let roles: Set<PointRole>
        switch (first, second) {
        case (.circle, .circle): roles = [.center]
        case let (.line(_, a, b), .line(_, c, d)):
            guard simd_distance(a, b) > 1e-8, simd_distance(c, d) > 1e-8 else { return [] }
            roles = [.endpointA, .endpointB]
        default: return []
        }
        return selectedSketchPoints.allSatisfy {
            ids.contains($0.entityID) && roles.contains($0.role)
        } ? ids : []
    }

    /// Full circles support both contact branches. Paired separated and shallow-
    /// overlap arc/circle contact uses the supporting circle, including off-span.
    var circleTangentOperands: [SketchEntity]? {
        let selected = selectedRadiusEntities
        guard selected.count == 2 else { return nil }
        if case .circle = selected[0], case .circle = selected[1] { return selected }
        guard let arc = selected.first(where: { if case .arc = $0 { return true }; return false }),
              let circle = selected.first(where: { if case .circle = $0 { return true }; return false }),
              case let .arc(_, a, ra, _, _) = arc,
              case let .circle(_, b, rb) = circle else { return nil }
        let delta = b - a
        // Native shallow overlap separates externally; a larger arc with a
        // deeply intersecting or fully nested smaller circle uses internal
        // contact. Coincident centers and exact branch boundaries remain unverified.
        let distance = simd_length(delta)
        let external = distance > max(ra, rb)
        let internalOverlap = ra > rb && distance > ra - rb && distance < ra
        let internalNested = ra > rb && distance > 1e-9 && distance < ra - rb
        let smallerArcOverlap = ra < rb && distance > rb - ra && distance < rb
        let smallerArcNested = ra < rb && distance > 1e-9 && distance < rb - ra
        guard external || internalOverlap || internalNested || smallerArcOverlap || smallerArcNested else { return nil }
        return selected
    }

    /// Points explicitly addressable by the constraint model. Primitive
    /// rectangles expose only their two stored diagonal corners here; this
    /// deliberately does not decompose them into edges or lose dimensions.
    var disconnectOperands: [ConstraintRef] {
        guard mode.isSketching, mode.sketchTool == nil, let sketch = activeSketch else { return [] }
        if !selectedSketchPoints.isEmpty {
            return selectedSketchPoints.compactMap { point in
                guard let entity = sketch.entities.first(where: { $0.id == point.entityID }),
                      SketchHitTester.modelPoints(of: entity).contains(where: { $0.role == point.role })
                else { return nil }
                return ConstraintRef(entityID: point.entityID, role: point.role)
            }
        }
        return sketch.entities.filter { selectedSketchEntityIDs.contains($0.id) }.flatMap { entity in
            SketchHitTester.modelPoints(of: entity).map {
                ConstraintRef(entityID: entity.id, role: $0.role)
            }
        }
    }

    var canDisconnectSketchSelection: Bool {
        guard let sketch = activeSketch else { return false }
        let operands = disconnectOperands
        if sketch.constraints.contains(where: { disconnects($0, operands: operands) }) { return true }
        for ref in operands where isImplicitConnectionEndpoint(ref, in: sketch)
            && !sketch.disconnectedEndpoints.contains(ref) {
            guard let p = localPoint(ref, in: sketch) else { continue }
            for entity in sketch.entities where entity.id != ref.entityID {
                for (role, q) in SketchHitTester.modelPoints(of: entity)
                    where role == .endpointA || role == .endpointB {
                    let other = ConstraintRef(entityID: entity.id, role: role)
                    if !sketch.disconnectedEndpoints.contains(other), simd_distance(p, q) < 1e-6 { return true }
                }
            }
        }
        return false
    }

    /// Only explicit locks on the selected operands are removable here. A
    /// rectangle's other side (or an unrelated operand in a multi-ref Lock)
    /// must not be unlocked as a side effect.
    var canUnlockSketchSelection: Bool {
        guard let sketch = activeSketch,
              let refs = constraintRefs(for: .fixed, in: sketch), !refs.isEmpty else { return false }
        return refs.allSatisfy { ref in
            sketch.constraints.contains { $0.kind == .fixed && $0.refs.contains(ref) }
        }
    }

    var pointAndDistinctLineRefs: [ConstraintRef]? {
        guard selectedSketchPoints.count == 1, let point = selectedSketchPoints.first,
              selectedLineEntities.count == 1, let line = selectedLineEntities.first,
              point.entityID != line.id else { return nil }
        return [.init(entityID: point.entityID, role: point.role),
                .init(entityID: line.id, role: .whole)]
    }

    // MARK: - Constraint glyphs + delete (plan §C3)

    /// A constraint's on-canvas glyph: a short code badge at the relationship's
    /// location. World-space anchor so the overlay reprojects each camera move;
    /// `slot` fans out glyphs that share an anchor so each stays tappable.
    struct SketchConstraintGlyph: Identifiable {
        let id: UUID           // the constraint's id
        /// The sketch this glyph belongs to (see `SketchDimensionLabel`).
        let sketchID: SketchID
        let kind: SketchConstraintKind
        let code: String
        let worldAnchor: SIMD3<Double>
        let slot: Int
        var isRectangleCenterLock = false
        var isCircleCenterConnection = false
        /// World-space endpoints of the primary operand line when this constraint
        /// applies to a line (or a 2-point H/V pair), so the overlay offsets the
        /// badge cleanly perpendicular to the line rather than sitting on it.
        var worldLineStart: SIMD3<Double>? = nil
        var worldLineEnd: SIMD3<Double>? = nil
        /// Dashed extension segment connecting a tangent line endpoint to the
        /// tangent contact point on its circle/arc when the segment stops short.
        var worldTangentExtensionStart: SIMD3<Double>? = nil
        var worldTangentExtensionEnd: SIMD3<Double>? = nil
    }

    /// Constraint glyphs to render in the sketch overlay.
    var sketchConstraintGlyphs: [SketchConstraintGlyph] {
        _ = session.changeCount
        var out: [SketchConstraintGlyph] = []
        var slotAt: [String: Int] = [:] // stack glyphs sharing an anchor
        for sketch in annotatedSketches(alwaysShow: AppSettings.shared.alwaysShowConstraints) {
            let migratedEdges = migratedRectangleEdgeIDs(in: sketch)
            for c in sketch.constraints {
                // Native migrated rectangle corner Locks read through hollow
                // green corners and contextual Unlock, not an overlaid badge.
                // Explicit Items selection/conflict diagnosis remain accessible.
                if c.kind == .fixed, c.refs.count == 1,
                   migratedEdges.contains(c.refs[0].entityID),
                   c.refs[0].role == .endpointA || c.refs[0].role == .endpointB,
                   selectedConstraintID != c.id,
                   !sketchConflictAttribution.constraintIDs.contains(c.id) { continue }
                // Rotation preserves the primitive's structural rules in the
                // solver, without exposing a new cluster of implicit badges.
                // Items selection and conflict diagnosis still expose a rule.
                if selectedConstraintID != c.id,
                   !sketchConflictAttribution.constraintIDs.contains(c.id),
                   RectangleConstruction.isStructuralRelation(c, in: sketch) { continue }
                // Native axis-rectangle side Locks read through their green
                // corners/edges and contextual Unlock, not a midpoint badge.
                if c.kind == .fixed, c.refs.count == 1,
                   let edge = c.refs[0].rectangleEdge, (0..<4).contains(edge),
                   sketch.entities.contains(where: {
                       if case .rect = $0 { return $0.id == c.refs[0].entityID }
                       return false
                   }) { continue }
                guard annotationIsVisible(refs: c.refs,
                    alwaysShow: AppSettings.shared.alwaysShowConstraints,
                    explicitlySelected: selectedConstraintID == c.id) else { continue }
                guard let local = constraintAnchorLocal(c, in: sketch) else { continue }
                // Key by sketch too: two sketches on different planes can share
                // plane-local coordinates without their glyphs overlapping.
                let key = "\(sketch.id)-\((local.x * 100).rounded())-\((local.y * 100).rounded())"
                let slot = slotAt[key, default: 0]
                slotAt[key] = slot + 1
                var worldLineStart: SIMD3<Double>? = nil
                var worldLineEnd: SIMD3<Double>? = nil
                var worldTangentExtensionStart: SIMD3<Double>? = nil
                var worldTangentExtensionEnd: SIMD3<Double>? = nil
                if let tangent = lineCircleTangentGeometry(c, in: sketch) {
                    worldLineStart = sketch.plane.toWorld(tangent.lineStart)
                    worldLineEnd = sketch.plane.toWorld(tangent.lineEnd)
                    if let ext = tangent.extension {
                        worldTangentExtensionStart = sketch.plane.toWorld(ext.0)
                        worldTangentExtensionEnd = sketch.plane.toWorld(ext.1)
                    }
                } else if c.refs.count == 2,
                   (c.kind == .horizontal || c.kind == .vertical),
                   let p0 = localPoint(c.refs[0], in: sketch),
                   let p1 = localPoint(c.refs[1], in: sketch),
                   simd_distance(p0, p1) > 1e-6 {
                    worldLineStart = sketch.plane.toWorld(p0)
                    worldLineEnd = sketch.plane.toWorld(p1)
                } else if let lineRef = c.refs.first(where: { $0.role == .whole }),
                          let (a, b) = lineEndpoints(lineRef.entityID, in: sketch) {
                    worldLineStart = sketch.plane.toWorld(a)
                    worldLineEnd = sketch.plane.toWorld(b)
                }
                out.append(SketchConstraintGlyph(
                    id: c.id, sketchID: sketch.id, kind: c.kind,
                    code: Self.constraintCode(c.kind),
                    worldAnchor: sketch.plane.toWorld(local), slot: slot,
                    isRectangleCenterLock: c.kind == .fixed && c.refs.count == 1 &&
                        c.refs[0].role == .center && sketch.entities.contains(where: {
                            switch $0 {
                            case .rect, .circle: return $0.id == c.refs[0].entityID
                            default: return false
                            }
                        }) || (c.kind == .fixed && c.refs.count == 1 && c.refs[0].role == .center &&
                               RectangleConstruction.centerDiagonalReferences(c.refs[0].entityID, in: sketch) != nil),
                    isCircleCenterConnection: c.kind == .coincident && c.refs.count == 2 &&
                        c.refs.allSatisfy { ref in
                            ref.role == .center && sketch.entities.contains {
                                if case .circle = $0 { return $0.id == ref.entityID }
                                return false
                            }
                        },
                    worldLineStart: worldLineStart,
                    worldLineEnd: worldLineEnd,
                    worldTangentExtensionStart: worldTangentExtensionStart,
                    worldTangentExtensionEnd: worldTangentExtensionEnd
                ))
            }
        }
        return out
    }

    /// True when a constraint or dimension glyph is selected (enables Delete).
    var hasSketchGlyphSelection: Bool {
        selectedConstraintID != nil || selectedDimensionID != nil
    }

    // MARK: - Sketch mirror (plan §B, contract D)

    /// The single selected `.line` that can serve as a mirror axis plus the
    /// other selected entities to reflect across it, or nil when the selection
    /// has no unambiguous axis (zero or ≥2 lines) or nothing to mirror.
    var sketchMirrorAxisAndSources: (axis: UUID, sources: [UUID])? {
        guard mode.isSketching, let sketch = activeSketch else { return nil }
        let selected = sketch.entities.filter { selectedSketchEntityIDs.contains($0.id) }
        let lines = selected.filter { if case .line = $0 { return true } else { return false } }
        guard lines.count == 1 else { return nil } // need exactly one axis line
        let axis = lines[0].id
        let sources = selected.map(\.id).filter { $0 != axis }
        guard !sources.isEmpty else { return nil }  // need something to mirror
        return (axis, sources)
    }

    /// True when the sketch selection has a single line axis and ≥1 other
    /// entity to mirror across it (contract D).
    var canMirrorSketchSelection: Bool { sketchMirrorAxisAndSources != nil }

    /// Sketch ▸ Mirror armed: the entities to reflect, held while the user
    /// taps the line to mirror across. Transient, like the symmetry pick.
    var pendingSketchMirrorIDs: [UUID] = []
    var isPickingSketchMirrorAxis: Bool { !pendingSketchMirrorIDs.isEmpty }

    /// What Mirror would reflect: the selected entities, plus the owners of
    /// selected points — a click near a corner selects the point, and the
    /// user still means the shape it belongs to.
    var sketchMirrorSourceIDs: Set<UUID> {
        guard mode.isSketching else { return [] }
        return selectedSketchEntityIDs.union(selectedSketchPoints.map(\.entityID))
    }

    /// Sketch shapes picked in the MODEL view — a clicked-on region (the
    /// filled shape that opens Extrude) or lines picked with Select — as the
    /// one sketch they lie in and their entities. Transform ▸ Mirror acts on
    /// them in 3D, across a face or plane, like a body.
    var modelSketchMirrorTarget: (sketchID: SketchID, ids: Set<UUID>)? {
        if let picked = pickedProfileForMirror { return picked }
        guard modelSketchSelection.count == 1, let only = modelSketchSelection.first else { return nil }
        return (only.sketch.id, only.ids)
    }

    var canMirrorModelSketchSelection: Bool { modelSketchMirrorTarget != nil }

    /// Transform ▸ Mirror is live: bodies, sketch shapes, or a plane are selected.
    var canMirrorFromModelView: Bool {
        !selection.isEmpty || canMirrorModelSketchSelection || selectedPlane != nil
    }

    /// A clicked-on sketch region as its sketch and boundary entities —
    /// clicking inside a closed shape selects the region, not its lines.
    private var pickedProfileForMirror: (sketchID: SketchID, ids: Set<UUID>)? {
        guard let context = toolContext, context.sourceBody == nil,
              let sketchID = context.sketchID else { return nil }
        let ids = context.profile.sourceEntityIDs
            .union(context.extraProfiles.flatMap(\.profile.sourceEntityIDs))
        return ids.isEmpty ? nil : (sketchID, ids)
    }

    /// Held while "Pick a Face or Plane…" waits, for a sketch-shape mirror.
    var mirrorSketchTarget: (sketchID: SketchID, ids: Set<UUID>)?

    /// The Cancel button on the sketching pill while a line is being picked
    /// for Symmetry or for Mirror (title + accessibility id).
    var sketchAxisPickCancel: (title: String, id: String)? {
        if isPickingSymmetryAxis { return ("Cancel Symmetry", "CancelSymmetry") }
        if isPickingSketchMirrorAxis { return ("Cancel Mirror", "CancelSketchMirror") }
        if isPickingSketchHostPlane { return ("Cancel", "CancelMoveSketchToPlane") }
        return nil
    }

    /// Items-panel rows for the active sketch's constraints.
    var activeSketchConstraintRows: [(id: UUID, kind: SketchConstraintKind, code: String, title: String)] {
        _ = session.changeCount
        guard let sketch = activeSketch else { return [] }
        return sketch.constraints.map {
            (id: $0.id, kind: $0.kind, code: Self.constraintCode($0.kind), title: Self.constraintTitle($0.kind))
        }
    }

    /// Items-panel rows for the active sketch's dimensions.
    var activeSketchDimensionRows: [(id: UUID, code: String, title: String)] {
        _ = session.changeCount
        guard let sketch = activeSketch else { return [] }
        return sketch.dimensions.map { d in
            let title = Self.dimensionTitle(d)
            let code: String
            switch d.kind {
            case .distance: code = "↔"
            case .radius: code = "R"
            case .diameter: code = "⌀"
            case .angle: code = "∠"
            case .horizontal: code = "↔"
            case .vertical: code = "↕"
            }
            return (id: d.id, code: code, title: title)
        }
    }

    // MARK: - Sketch dimensions (plan §C2, spec §2.2)

    /// A dimension label to draw in the sketch overlay: a driving dimension, or
    /// the live candidate for the current selection (`dimensionID == nil`).
    /// Positions are WORLD-space so the overlay reprojects them each camera move.
    var temporaryDiameterLabelOffsets: [UUID: SIMD2<Double>] = [:]

    struct SketchDimensionLabel: Identifiable {
        let id: String
        /// The sketch this label annotates. Outside sketch mode the overlay
        /// uses it to open the right sketch before editing.
        let sketchID: SketchID
        let dimensionID: UUID?
        let kind: DimensionKind
        let refs: [ConstraintRef]
        /// Display value (degrees for `.angle`, sketch units otherwise).
        let displayValue: Double
        let text: String
        let worldAnchor: SIMD3<Double>
        let worldStart: SIMD3<Double>
        let worldEnd: SIMD3<Double>
        // Arc sweep annotations follow the actual sweep, including major arcs.
        // World points keep the leader aligned when the camera/plane changes.
        var worldDiameterLabelAnchor: SIMD3<Double>? = nil
        /// Where a dragged linear label's text sits (nil = the default leader).
        var worldLinearLabelAnchor: SIMD3<Double>? = nil
        var isPolygonSideCount = false
        var hasExpression = false
        var isStandaloneLineLength = false
        var isProjectedLineLength = false
        var worldLineStart: SIMD3<Double>? = nil
        var worldLineEnd: SIMD3<Double>? = nil
        var isRectangleSize = false
        var axisRectangleEdge: Int? = nil
        var worldRectangleCenter: SIMD3<Double>? = nil
        var isArcRadius = false
        var isCircleRadius = false
        var hasCircleRadiusDirection = false
        var worldArcCenter: SIMD3<Double>? = nil
        var worldArcPoints: [SIMD3<Double>] = []
        var sketchPlane: SketchPlane? = nil
        var angleLine1: (start: SIMD2<Double>, end: SIMD2<Double>)? = nil
        var angleLine2: (start: SIMD2<Double>, end: SIMD2<Double>)? = nil
    }

    /// In-flight inline edit of a dimension field (the candidate or an existing
    /// dimension). Non-nil while the numeric field is open in the overlay.
    struct DimensionEdit: Equatable {
        var sessionID = UUID()
        var labelID: String
        var dimensionID: UUID?
        var kind: DimensionKind
        var refs: [ConstraintRef]
        var text: String
        // Exact measured mm (degrees for angles), separate from rounded UI text.
        // Retained expressions are evaluated instead and never use this seed.
        var measuredSeed: Double? = nil
        var validationMessage: String? = nil
        var isPolygonSideCount = false
        var axisRectangleEdge: Int? = nil
        var isPendingRectangleBaseline = false
        var hardwareInitiated = false
    }
    // Input-mode preference survives individual dimension edit sessions.
    var dimensionUsesSystemKeyboard = AppSettings.prefersSystemKeyboard
    var editingDimension: DimensionEdit?

    // The field keeps its own SwiftUI text state. Mirror drafts without
    // observable writes on the TextField binding/render path (which previously
    // caused a render loop). Session identity prevents stale drafts being used
    // for a different badge or a reopened editor.
    @ObservationIgnored var dimensionDraft: (sessionID: UUID, text: String, changed: Bool)?

    /// Numeric commits normally leave a driving dimension. The unlocked solve
    /// path remains available to callers, but the keypad lock key independently
    /// adds/removes the unchanged measured dimension through toggleDimensionLock.
    var dimensionCommitLocked = true

    var selectedRectangleDimensionEdges: [UUID]? {
        let releasedCenter = mode.sketchTool == .rect && rectangleType == .threePoint &&
            selectedSketchPoints.count == 1 && selectedSketchPoints.first?.role == .center &&
            selectedSketchEntityIDs.contains(selectedSketchPoints.first!.entityID)
        guard selectedSketchPoints.isEmpty || releasedCenter else { return nil }
        guard let sketch = activeSketch,
              let first = selectedSketchEntities.first,
              let loop = RectangleConstruction.dimensionEdges(containing: first.id, in: sketch),
              Set(loop) == selectedSketchEntityIDs else { return nil }
        return loop
    }

    /// A single side still belongs to its saved migrated center rectangle.
    /// Keep this distinct from arbitrary connected lines and point selection.
    var selectedMigratedRectangleEdges: [UUID]? {
        guard selectedSketchPoints.isEmpty, selectedSketchEntityIDs.count == 1,
              let id = selectedSketchEntityIDs.first, let sketch = activeSketch else { return nil }
        return sketch.rotatedRectangleEdges.values.first { ids in
            ids.count == 4 && Set(ids).count == 4 && ids.contains(id) &&
            ids.allSatisfy { edgeID in sketch.entities.contains {
                if case .line = $0 { return $0.id == edgeID }; return false
            } }
        }
    }

    var selectedMigratedRectangleCornerEdges: [UUID]? {
        guard selectedSketchEntityIDs.isEmpty, selectedSketchPoints.count == 1,
              let point = selectedSketchPoints.first,
              point.role == .endpointA || point.role == .endpointB,
              let sketch = activeSketch else { return nil }
        return sketch.rotatedRectangleEdges.values.first { ids in
            ids.count == 4 && Set(ids).count == 4 && ids.contains(point.entityID) &&
            ids.allSatisfy { id in
                if case .line? = sketchEntity(id, in: sketch) { return true }
                return false
            }
        }
    }

    var selectedMigratedRectangleCornerMarker: SketchPointMarker? {
        guard selectedMigratedRectangleCornerEdges != nil,
              let point = selectedSketchPoints.first, let sketch = activeSketch,
              let local = localPoint(.init(entityID: point.entityID, role: point.role), in: sketch) else { return nil }
        return SketchPointMarker(id: "selectedMigratedCorner",
            world: SIMD3<Float>(sketch.plane.toWorld(local)), state: .free,
            isRectangleCorner: true, isSelected: true)
    }

    /// The dimension the current selection would create (auto-shown as an
    /// editable candidate label; also what the palette Dimension action edits).
    var dimensionCandidate: (kind: DimensionKind, refs: [ConstraintRef])? {
        guard mode.isSketching else { return nil }
        if selectedSketchEntityIDs.isEmpty, selectedSketchPoints.isEmpty,
           let id = retainedCircleCenterReadoutID, let sketch = activeSketch,
           case .circle? = sketchEntity(id, in: sketch) {
            return (AppSettings.shared.circularAnnotations == .alwaysRadius ? .radius : .diameter,
                    [.init(entityID: id, role: .whole)])
        }
        if let edges = selectedRectangleDimensionEdges {
            return (.distance, Self.lineLengthRefs(edges[0]))
        }
        let lines = selectedLineEntities
        let radii = selectedRadiusEntities
        let pts = Array(selectedSketchPoints)
        func pRef(_ p: SketchPointSelection) -> ConstraintRef {
            ConstraintRef(entityID: p.entityID, role: p.role)
        }
        // Two lines → angle.
        if lines.count == 2, radii.isEmpty, pts.isEmpty {
            return (.angle, [ConstraintRef(entityID: lines[0].id, role: .whole),
                             ConstraintRef(entityID: lines[1].id, role: .whole)])
        }
        // Two points → distance.
        if pts.count == 2 {
            return (.distance, [pRef(pts[0]), pRef(pts[1])])
        }
        // One point + one line → point-to-line distance.
        if pts.count == 1, lines.count == 1 {
            return (.distance, [pRef(pts[0]), ConstraintRef(entityID: lines[0].id, role: .whole)])
        }
        // Single line → length.
        if lines.count == 1, radii.isEmpty, pts.isEmpty {
            let id = lines[0].id
            return (.distance, [ConstraintRef(entityID: id, role: .endpointA),
                                ConstraintRef(entityID: id, role: .endpointB)])
        }
        // Single circle → diameter; arc / polygon → radius. A FULL circle reads
        // Ø everywhere else in the app — `LiveDimensionKit` draws Ø while you
        // drag one out — so offering R on release meant the same circle showed
        // two different numbers seconds apart. An arc's radius is the useful
        // value (and what its centre-and-sweep is defined by), so it keeps R.
        if radii.count == 1, lines.isEmpty, pts.isEmpty ||
            (pts == [.init(entityID: radii[0].id, role: .center)] &&
             selectedCircleCenterID == radii[0].id) {
            let entity = radii[0]
            let isFullCircle: Bool
            if case .circle = entity { isFullCircle = true } else { isFullCircle = false }
            return (isFullCircle && AppSettings.shared.circularAnnotations != .alwaysRadius ? .diameter : .radius,
                    [ConstraintRef(entityID: entity.id, role: .whole)])
        }
        // Single rectangle → width (its height is offered as a second label;
        // see `sketchDimensionLabels`). A rect's solver points are its two
        // corners, so width/height are axis distances between them, not the
        // corner-to-corner `.distance` — that would dimension the diagonal.
        if let rect = selectedRectEntities.first, selectedRectEntities.count == 1,
           lines.isEmpty, radii.isEmpty,
           pts.isEmpty || (mode.sketchTool == .rect && rectangleType == .center &&
                selectedSketchPoints == [.init(entityID: rect.id, role: .center)]) {
            return (.horizontal, Self.rectCornerRefs(rect.id))
        }
        return nil
    }

    /// True when the palette Dimension action can act on the selection.
    var canDimensionSelection: Bool { dimensionCandidate != nil }

    /// The dimension kinds offered by the adaptive Dimension action. A sloped
    /// line has three useful measurements in its true length plus its
    /// horizontal and vertical projections. Axis-aligned lines keep the single
    /// unambiguous length action rather than showing duplicate values.
    var dimensionKindChoices: [DimensionKind] {
        guard let candidate = dimensionCandidate else { return [] }
        guard candidate.kind == .distance,
              selectedSketchPoints.isEmpty,
              selectedLineEntities.count == 1,
              selectedSketchEntityIDs.count == 1,
              case let .line(_, a, b) = selectedLineEntities[0] else {
            return [candidate.kind]
        }
        let delta = b - a
        guard abs(delta.x) > 1e-9, abs(delta.y) > 1e-9 else {
            return [candidate.kind]
        }
        return [.distance, .horizontal, .vertical]
    }

    var sketchDimensionLabels: [SketchDimensionLabel] {
        _ = session.changeCount
        // Native Trim suppresses numeric readouts: the selected boundary must
        // receive the tap, even where a polygon count or length badge sits.
        // Keep the selection and saved annotations intact for leaving Trim.
        if mode.sketchTool == .trim { return [] }
        let unit = AppSettings.shared.unit
        var labels: [SketchDimensionLabel] = []

        func makeLabel(id: String, in sketch: Sketch, dimensionID: UUID?, kind: DimensionKind,
                       refs: [ConstraintRef], value: Double, presentationEdgeID: UUID? = nil,
                       axisPresentationEdge: Int? = nil) -> SketchDimensionLabel? {
            var kind = kind
            var value = value
            if (kind == .radius || kind == .diameter), refs.count == 1,
               case .circle? = sketchEntity(refs[0].entityID, in: sketch) {
                let displayed: DimensionKind = AppSettings.shared.circularAnnotations == .alwaysRadius ? .radius : .diameter
                if kind != displayed {
                    value *= displayed == .radius ? 0.5 : 2
                    kind = displayed
                }
            }
            guard var g = dimensionGeometry(kind: kind, refs: refs, in: sketch) else { return nil }
            var projectedLine: (SIMD2<Double>, SIMD2<Double>)?
            if (kind == .horizontal || kind == .vertical), refs.count == 2,
               refs[0].entityID == refs[1].entityID,
               Set(refs.map(\.role)) == Set([PointRole.endpointA, .endpointB]),
               case let .line(_, a, b)? = sketchEntity(refs[0].entityID, in: sketch),
               RectangleConstruction.dimensionEdges(containing: refs[0].entityID, in: sketch) == nil {
                let mid = (a + b) / 2
                g = kind == .horizontal
                    ? (mid, SIMD2(a.x, mid.y), SIMD2(b.x, mid.y))
                    : (mid, SIMD2(mid.x, a.y), SIMD2(mid.x, b.y))
                projectedLine = (a, b)
            }
            if kind == .radius, let id = refs.first?.entityID,
               case let .circle(_, center, radius)? = sketchEntity(id, in: sketch),
               let direction = sketch.circleRadiusDirections[id],
               direction.x.isFinite, direction.y.isFinite, simd_length(direction) > 1e-9 {
                g.start = center
                g.end = center + simd_normalize(direction) * radius
                g.anchor = (g.start + g.end) / 2
            }
            if kind == .distance, refs.count == 2, refs[0].entityID == refs[1].entityID,
               Set(refs.map(\.role)) == Set([PointRole.endpointA, .endpointB]),
               let group = selectedMigratedRectangleEdges ?? selectedMigratedRectangleCornerEdges,
               let dimensionIndex = group.firstIndex(of: refs[0].entityID) {
                var presentationID: UUID?
                if let selectedID = selectedSketchEntityIDs.first,
                   let selectedIndex = group.firstIndex(of: selectedID),
                   selectedIndex % 2 == dimensionIndex % 2 {
                    presentationID = selectedID
                } else if let point = selectedSketchPoints.first,
                          let index = group.firstIndex(of: point.entityID) {
                    let adjacent = (index + (point.role == .endpointA ? 3 : 1)) % 4
                    presentationID = group[index % 2 == dimensionIndex % 2 ? index : adjacent]
                }
                if let presentationID, case let .line(_, a, b)? = sketchEntity(presentationID, in: sketch) {
                    // Reposition the saved annotation, never its driving refs.
                    g.start = a
                    g.end = b
                    g.anchor = (a + b) / 2
                }
            }
            if let presentationEdgeID,
               case let .line(_, a, b)? = sketchEntity(presentationEdgeID, in: sketch) {
                g.start = a
                g.end = b
                g.anchor = (a + b) / 2
            }
            var axisEdgeIndex: Int?
            if kind == .horizontal || kind == .vertical, refs.count == 2,
               refs[0].entityID == refs[1].entityID,
               let entity = sketchEntity(refs[0].entityID, in: sketch), case .rect = entity {
                let storedEdge = dimensionID.flatMap { id in
                    sketch.dimensions.first(where: { $0.id == id })?.rectangleLabelEdges?.last
                }
                let selectedSide = selectedAxisRectangleEdge?.id == entity.id &&
                    selectedSketchEntityIDs == [entity.id]
                if let edgeIndex = axisPresentationEdge ?? (selectedSide ? nil : storedEdge),
                   (kind == .horizontal) == (edgeIndex % 2 == 0),
                   let edge = RectangleConstruction.axisEdge(entity, index: edgeIndex) {
                    g.start = edge.a; g.end = edge.b; g.anchor = (edge.a + edge.b) / 2
                }
                axisEdgeIndex = (0..<4).first { index in
                    guard (kind == .horizontal) == (index % 2 == 0),
                          let edge = RectangleConstruction.axisEdge(entity, index: index) else { return false }
                    return simd_distance((edge.a + edge.b) / 2, g.anchor) < 1e-9
                }
            }
            // Angles are unitless; lengths follow the display unit. The
            // document itself always stores millimetres — `value` is mm here.
            // Radius and diameter carry the CAD leader (R / Ø, the same
            // `LiveDimensionKit.Kind.prefix` the drag readout uses): a bare
            // "20 mm" on a circle says nothing about which one it is.
            let text: String
            switch kind {
            case .angle:
                text = String(format: "%.2f", value) + "°"
            case .radius:
                text = LiveDimensionKit.Kind.radius.prefix
                    + unit.compactLengthString(fromMM: value)
            case .diameter:
                text = LiveDimensionKit.Kind.diameter.prefix
                    + unit.compactLengthString(fromMM: value)
            default:
                text = unit.compactLengthString(fromMM: value)
            }
            var label = SketchDimensionLabel(
                id: id, sketchID: sketch.id, dimensionID: dimensionID, kind: kind, refs: refs,
                displayValue: value, text: text,
                worldAnchor: sketch.plane.toWorld(g.anchor),
                worldStart: sketch.plane.toWorld(g.start),
                worldEnd: sketch.plane.toWorld(g.end)
            )
            label.axisRectangleEdge = axisEdgeIndex
            if kind == .angle, refs.count == 2,
               let (a1, b1) = lineEndpoints(refs[0].entityID, in: sketch),
               let (a2, b2) = lineEndpoints(refs[1].entityID, in: sketch) {
                label.sketchPlane = sketch.plane
                label.angleLine1 = (start: a1, end: b1)
                label.angleLine2 = (start: a2, end: b2)
            }
            if let (a, b) = projectedLine {
                label.isStandaloneLineLength = true
                label.isProjectedLineLength = true
                label.worldLineStart = sketch.plane.toWorld(a)
                label.worldLineEnd = sketch.plane.toWorld(b)
            }
            if let dimensionID, let dimension = sketch.dimensions.first(where: { $0.id == dimensionID }) {
                label.hasExpression = dimension.formula != nil || dimension.displayExpression != nil
            }
            if kind == .diameter, let entityID = refs.first?.entityID {
                let stored = dimensionID.flatMap { id in
                    sketch.dimensions.first(where: { $0.id == id })?.labelOffset
                }
                if let offset = stored ?? temporaryDiameterLabelOffsets[entityID] {
                    let center = (g.start + g.end) / 2
                    label.worldDiameterLabelAnchor = sketch.plane.toWorld(center + offset)
                }
            }
            // A dragged linear label: the saved (driving) or selection-lived
            // (measured) offset of its text from the line's midpoint.
            if kind == .distance, let entityID = refs.first?.entityID, refs.count == 2,
               refs.allSatisfy({ $0.entityID == entityID }) {
                let stored = dimensionID.flatMap { id in
                    sketch.dimensions.first(where: { $0.id == id })?.labelOffset
                }
                if let offset = stored ?? temporaryDiameterLabelOffsets[entityID] {
                    label.worldLinearLabelAnchor = sketch.plane.toWorld((g.start + g.end) / 2 + offset)
                }
            }
            if kind == .distance, let first = refs.first,
               refs.count == 2, refs.allSatisfy({ $0.entityID == first.entityID }),
               case .line? = sketchEntity(first.entityID, in: sketch) {
                if let edges = RectangleConstruction.dimensionEdges(containing: first.entityID, in: sketch) {
                    let centers = edges.compactMap { sketchEntity($0, in: sketch) }.map(Self.entityCenter)
                    if centers.count == 4 {
                        label.isRectangleSize = true
                        label.worldRectangleCenter = sketch.plane.toWorld(centers.reduce(.zero, +) / 4)
                    }
                } else {
                    label.isStandaloneLineLength = true
                }
            }
            if (kind == .horizontal || kind == .vertical), refs.count == 2,
               refs[0].entityID == refs[1].entityID,
               case let .rect(_, lo, hi)? = sketchEntity(refs[0].entityID, in: sketch) {
                label.isRectangleSize = true
                label.worldRectangleCenter = sketch.plane.toWorld((lo + hi) / 2)
            }
            if kind == .radius, let ref = refs.first,
               let entity = sketchEntity(ref.entityID, in: sketch) {
                switch entity {
                case .arc, .polygon: label.isArcRadius = true
                case .circle:
                    label.isArcRadius = true
                    label.isCircleRadius = true
                    label.hasCircleRadiusDirection = sketch.circleRadiusDirections[ref.entityID] != nil
                default: break
                }
            }
            if kind == .angle, refs.count == 1,
               case let .arc(_, center, radius, start, end)? =
                    sketchEntity(refs[0].entityID, in: sketch) {
                let sweep = SketchEntity.arcSweep(startAngle: start, endAngle: end)
                let count = max(8, Int(ceil(sweep / (.pi / 64))))
                label.worldArcCenter = sketch.plane.toWorld(center)
                label.worldArcPoints = (0...count).map { index in
                    let angle = start + sweep * Double(index) / Double(count)
                    return sketch.plane.toWorld(center + SIMD2(cos(angle), sin(angle)) * radius)
                }
            }
            return label
        }

        for sketch in annotatedSketches(alwaysShow: AppSettings.shared.alwaysShowDimensions,
                                       restrictDimensionsToActiveSketch: true) {
            for d in sketch.dimensions {
                guard annotationIsVisible(refs: d.refs,
                    alwaysShow: AppSettings.shared.alwaysShowDimensions,
                    explicitlySelected: selectedDimensionID == d.id
                        || editingDimension?.dimensionID == d.id
                        || (sketch.id == activeSketch?.id && d.kind == .distance &&
                            d.refs.count == 2 && d.refs[0].entityID == d.refs[1].entityID &&
                            Set(d.refs.map(\.role)) == Set([PointRole.endpointA, .endpointB]) &&
                            (selectedMigratedRectangleEdges?.contains(d.refs[0].entityID) == true ||
                             selectedMigratedRectangleCornerEdges?.contains(d.refs[0].entityID) == true))) else { continue }
                // Keep genuine geometry differences visible, but do not let a
                // negligible solver residual move a satisfied driving dimension
                // across a decimal rounding tie after editing another size.
                let stored = d.kind == .angle ? d.value * 180 / .pi : d.value
                let measured = measuredValue(kind: d.kind, refs: d.refs, in: sketch) ?? stored
                let display = abs(measured - stored) <= max(1, abs(stored)) * 1e-10
                    ? stored : measured
                if let label = makeLabel(id: d.id.uuidString, in: sketch, dimensionID: d.id,
                                         kind: d.kind, refs: d.refs, value: display) {
                    labels.append(label)
                    // Saved sides remain visible beside a perpendicular edge's
                    // adjacent readout, or after a successful size commit. All
                    // aliases share one driving dimension and identical refs.
                    if sketch.id == activeSketch?.id, let primary = label.axisRectangleEdge,
                       let saved = d.rectangleLabelEdges {
                        let perpendicularSelection = selectedAxisRectangleEdge.map { pick in
                            selectedSketchEntityIDs == [pick.id] && d.refs.allSatisfy { $0.entityID == pick.id } &&
                                (pick.index % 2 == 0) != (d.kind == .horizontal)
                        } == true
                        let retained = selectedSketchEntityIDs.isEmpty && selectedSketchPoints.isEmpty && selectedDimensionID == d.id
                        if perpendicularSelection || retained {
                            for side in Set(saved).sorted() where side != primary {
                                guard (0..<4).contains(side), (side % 2 == 0) == (d.kind == .horizontal) else { continue }
                                if let alias = makeLabel(id: d.id.uuidString + "-axis-side-\(side)",
                                    in: sketch, dimensionID: d.id, kind: d.kind, refs: d.refs,
                                    value: display, axisPresentationEdge: side) { labels.append(alias) }
                            }
                        }
                    }
                    // A committed selected size remains as two parallel
                    // readouts after native drops its edge/handle selection.
                    if sketch.id == activeSketch?.id, selectedDimensionID == d.id,
                       selectedSketchEntityIDs.isEmpty, selectedSketchPoints.isEmpty,
                       d.kind == .distance, d.refs.count == 2,
                       d.refs[0].entityID == d.refs[1].entityID,
                       Set(d.refs.map(\.role)) == Set([PointRole.endpointA, .endpointB]),
                       let group = sketch.rotatedRectangleEdges.values.first(where: { ids in
                           ids.count == 4 && Set(ids).count == 4 && ids.contains(d.refs[0].entityID) &&
                           ids.allSatisfy { if case .line? = sketchEntity($0, in: sketch) { return true }; return false }
                       }), let groupID = group.first, sketch.rectangleSizingAnchors[groupID] != nil,
                       let index = group.firstIndex(of: d.refs[0].entityID) {
                        let oppositeID = group[(index + 2) % 4]
                        if let opposite = makeLabel(id: d.id.uuidString + "-side-" + oppositeID.uuidString,
                            in: sketch, dimensionID: d.id, kind: d.kind, refs: d.refs,
                            value: display, presentationEdgeID: oppositeID) {
                            labels.append(opposite)
                        }
                    }
                    // One selected side exposes both adjacent sides. The extra
                    // readout is another presentation of the same driving size,
                    // not another dimension or a new solver reference.
                    if sketch.id == activeSketch?.id, d.kind == .distance,
                       d.refs.count == 2, d.refs[0].entityID == d.refs[1].entityID,
                       Set(d.refs.map(\.role)) == Set([PointRole.endpointA, .endpointB]),
                       let group = selectedMigratedRectangleEdges,
                       let groupID = group.first, sketch.rectangleSizingAnchors[groupID] != nil,
                       let selectedID = selectedSketchEntityIDs.first,
                       let selectedIndex = group.firstIndex(of: selectedID),
                       let drivingIndex = group.firstIndex(of: d.refs[0].entityID),
                       selectedIndex % 2 != drivingIndex % 2 {
                        let oppositeID = group[(drivingIndex + 2) % 4]
                        if let opposite = makeLabel(id: d.id.uuidString + "-side-" + oppositeID.uuidString,
                            in: sketch, dimensionID: d.id, kind: d.kind, refs: d.refs,
                            value: display, presentationEdgeID: oppositeID) {
                            labels.append(opposite)
                        }
                    }
                }
            }
        }

        // The live candidate belongs to the selection, which only exists in the
        // sketch being edited — so it stays active-sketch-only.
        guard let sketch = activeSketch else { return labels }

        // Live candidate — skip if an existing dimension already covers the
        // same refs+kind (so we don't double-draw once it's committed).
        func appendCandidate(id: String, kind: DimensionKind, refs: [ConstraintRef]) {
            // An opposite side shares the rectangle's saved driving size;
            // don't add a third temporary label over the same size family.
            if kind == .distance, refs.count == 2, refs[0].entityID == refs[1].entityID,
               let edges = selectedMigratedRectangleEdges,
               let index = edges.firstIndex(of: refs[0].entityID),
               sketch.dimensions.contains(where: { dimension in
                   guard dimension.kind == .distance, dimension.refs.count == 2,
                         dimension.refs[0].entityID == dimension.refs[1].entityID,
                         Set(dimension.refs.map(\.role)) == Set([PointRole.endpointA, .endpointB]),
                         let other = edges.firstIndex(of: dimension.refs[0].entityID) else { return false }
                   return index % 2 == other % 2
               }) { return }
            let refSet = Set(refs.map { "\($0.entityID)-\($0.role.rawValue)" })
            let existing = sketch.dimensions.contains { d in
                (d.kind == kind || ((d.kind == .radius || d.kind == .diameter)
                    && (kind == .radius || kind == .diameter))) &&
                Set(d.refs.map { "\($0.entityID)-\($0.role.rawValue)" }) == refSet
            }
            if !existing, let value = measuredValue(kind: kind, refs: refs, in: sketch),
               let label = makeLabel(id: id, in: sketch, dimensionID: nil,
                                     kind: kind, refs: refs, value: value) {
                labels.append(label)
            }
        }
        if let cand = dimensionCandidate {
            let displayKind: DimensionKind
            if dimensionKindChoices.count == 3, let id = cand.refs.first?.entityID,
               let preferred = sketch.lineDimensionKinds[id],
               dimensionKindChoices.contains(preferred) {
                displayKind = preferred
            } else { displayKind = cand.kind }
            appendCandidate(id: "candidate", kind: displayKind, refs: cand.refs)
            // A selected rectangle offers both its width (the palette's
            // candidate) and its height, each an editable label on its side.
            if cand.kind == .radius, cand.refs.count == 1,
               let ref = cand.refs.first,
               case .arc? = sketchEntity(ref.entityID, in: sketch) {
                appendCandidate(id: "candidate-arc-angle", kind: .angle, refs: cand.refs)
            } else if cand.kind == .horizontal {
                appendCandidate(id: "candidate-vertical", kind: .vertical, refs: cand.refs)
            } else if let edges = selectedRectangleDimensionEdges {
                appendCandidate(id: "candidate-height", kind: .distance,
                                refs: Self.lineLengthRefs(edges[1]))
            }
        }
        // Side count is a construction property, not a driving radius dimension.
        // Keep it available even when the polygon already has a saved radius.
        if selectedSketchEntityIDs.count == 1,
           let id = selectedSketchEntityIDs.first,
           case let .polygon(_, center, radius, sides, rotation)? = sketchEntity(id, in: sketch) {
            let extent = sides.isMultiple(of: 2) ? radius : radius * cos(.pi / Double(sides))
            let opposite = center - SIMD2(cos(rotation), sin(rotation)) * extent
            var count = SketchDimensionLabel(
                id: "polygon-count-\(id)", sketchID: sketch.id, dimensionID: nil,
                kind: .radius, refs: [ConstraintRef(entityID: id, role: .whole)],
                displayValue: Double(sides), text: L("\(sides) sides"),
                worldAnchor: sketch.plane.toWorld(opposite),
                worldStart: sketch.plane.toWorld(center), worldEnd: sketch.plane.toWorld(opposite))
            count.isPolygonSideCount = true
            labels.append(count)
        }
        return labels
    }

    var canTypeRectangleBaseline: Bool {
        mode.sketchTool == .rect && rectangleType == .threePoint &&
        rectangleBaseline != nil && rectanglePreview.count == 1 && editingDimension == nil
    }

    var pendingRectangleEditorAnchor: SIMD3<Double>? {
        guard editingDimension?.isPendingRectangleBaseline == true else { return nil }
        return liveDimensionLabels.first?.worldLabel
    }

    /// Open the inline numeric field for a label (tap on a dimension label).
    /// A label belonging to another sketch is a readout until that sketch is
    /// open — `commitDimensionEdit` and the solver both require it to be
    /// active — so enter it first, exactly as tapping the sketch in Items does.
    /// The entity the last sketch tap landed on, and when: a quick second
    /// tap on the length label that tap just brought up is the second half
    /// of a double-tap, not a request to type a length.
    var lastSketchGeometryTap: (entityID: UUID, sketchID: SketchID, time: Date)?
    static let sketchDoubleTapWindow: TimeInterval = 0.4

    // MARK: - Make Construction / Make Regular (plan §B9, spec §3.3)

    /// True when every selected sketch entity is construction geometry
    /// (palette toggle state; the next toggle then makes them regular).
    var selectionIsConstruction: Bool {
        guard let sketch = activeSketch, !selectedSketchEntityIDs.isEmpty else { return false }
        return selectedSketchEntityIDs.allSatisfy { sketch.isConstruction($0) }
    }

    /// Construct mode (sketch rail toggle): while on, everything the drawing
    /// tools commit arrives as construction geometry in the same undo step.
    /// Reset when a sketch is finished or another one is entered.
    var sketchConstructionMode = false

    // MARK: - Measure (spec §16.3)

    /// The Measure menu's types: Object Measurements (bodies, faces, edges
    /// and sketch shapes), Point-to-Point, and 3-Point Angle.
    nonisolated enum MeasureType: String, CaseIterable, Sendable {
        case object, pointToPoint, threePointAngle
        var title: String {
            switch self {
            case .object: return L("Object Measurements")
            case .pointToPoint: return L("Point-to-Point")
            case .threePointAngle: return L("3-Point Angle")
            }
        }
        var icon: String {
            switch self {
            case .object: return "cube"
            case .pointToPoint: return "ruler"
            case .threePointAngle: return "angle"
            }
        }
        /// Notable points a reading needs; 0 for Object Measurements.
        var pointCount: Int {
            switch self {
            case .object: return 0
            case .pointToPoint: return 2
            case .threePointAngle: return 3
            }
        }
    }

    /// Switching type starts the picks over.
    var measureType: MeasureType = .object {
        didSet { if oldValue != measureType { clearMeasurePicks() } }
    }

    /// View ▸ Show Pinned Measurements. Not persisted, like the display mode.
    var showPinnedMeasurements = true

    /// Notable points picked so far (world space). A tap past the type's
    /// count restarts.
    var measurePoints: [SIMD3<Double>] = [] {
        didSet { refreshMeasureRows() }
    }
    /// The body each of `measurePoints` was picked on (nil: a sketch point),
    /// so a pin moves with it.
    @ObservationIgnored
    var measurePointOwners: [BodyID?] = []

    /// Object Measurements: what has been tapped, in order. A second tap on
    /// the same thing takes it out again.
    var measureItems: [MeasureItem] = [] {
        didSet { refreshMeasureRows() }
    }

    /// The readings for the current picks — the panel's "Pin to Always
    /// Show" section. Kept, not computed: a minimum distance can cost a
    /// kernel call, and SwiftUI reads this on every pass.
    var measureRows: [MeasureRow] = []

    /// Measure ▸ Include X, Y, Z Deltas.
    var measureDeltas: Bool {
        get { AppSettings.shared.measureDeltas }
        set {
            AppSettings.shared.measureDeltas = newValue
            refreshMeasureRows()
        }
    }

    /// The row a panel hover or tap is pointing at: drawn brighter in the
    /// model, cleared by the next tap in the viewport.
    var highlightedMeasureRow: MeasureRow.Kind?

    /// The 3-Point Angle reading in degrees, once three points are picked.
    var measureAngle: Double? {
        guard measureType == .threePointAngle, measurePoints.count == 3 else { return nil }
        return MeasureKit.angleDegrees(measurePoints[0], vertex: measurePoints[1], measurePoints[2])
    }

    var measureResult: (distance: Double, deltas: SIMD3<Double>)? {
        guard measureType == .pointToPoint, measurePoints.count == 2 else { return nil }
        return MeasureKit.distance(a: measurePoints[0], b: measurePoints[1])
    }

    /// Where a pinned row without a span puts its label: the first picked
    /// item's centre.
    var measureAnchor: SIMD3<Double>? {
        guard let first = measureItems.first else { return measurePoints.first }
        switch first.geometry {
        case .point(let p): return p
        case .surface(_, _, let c), .solid(_, let c): return c
        case .curve(_, _, let polyline):
            guard !polyline.isEmpty else { return nil }
            return polyline[polyline.count / 2]
        }
    }

    /// The first reading as a pin, or nil while picks are missing.
    var measurementToPin: PinnedMeasurement? {
        measureRows.first.map(pinnedMeasurement(for:))
    }

    // MARK: Pins that follow their items

    /// A pin as it reads NOW: its items measured again on the current
    /// model (a moved body, a resized face), or, when it has no sources or
    /// one of them is gone, the reading it was pinned with. `items` are what
    /// it measures, for highlighting.
    struct LivePin {
        var pin: PinnedMeasurement
        var items: [MeasureItem]
    }

    /// Every pin as it reads now, laid out in the order they were pinned:
    /// each one's span keeps clear of the spans before it (two readings
    /// between the same pair of parallel walls no longer draw on one line).
    @ObservationIgnored
    var livePinLayout: (changeCount: Int, pins: [UUID: LivePin])?

    /// The spans the pinned readings draw, for the current reading to keep
    /// clear of.
    var pinnedSpans: [[SIMD3<Double>]] {
        session.document.pinnedMeasurements.map { livePin($0).pin.points }.filter { $0.count == 2 }
    }

    // MARK: Shift-click two faces

    /// The selected face and a Shift-clicked second face (spec §16.3: a
    /// quick face-to-face distance without Measure mode).
    var quickFaceMeasure: [MeasureItem] = [] {
        didSet {
            let rows = quickFaceMeasure.count == 2 ? MeasureQuery.rows(for: quickFaceMeasure, deltas: false) : []
            let wanted: [MeasureRow.Kind] = [.parallelDistance, .minDistance, .centralDistance, .angle]
            quickFaceRows = wanted.compactMap { kind in
                rows.first { $0.kind == kind }.map {
                    MeasurementRow(label: $0.title, value: Self.formattedReading($0.value, quantity: $0.quantity),
                                   rank: MeasurementRow.rank(for: $0.kind))
                }
            }
            quickFaceSpan = rows.first { $0.kind == .parallelDistance && $0.points.count == 2 }?.points
                ?? rows.first { $0.kind == .minDistance }?.points
        }
    }
    private(set) var quickFaceRows: [MeasurementRow] = []
    var quickFaceSpan: [SIMD3<Double>]?

    /// The pin a Pinned row's hover or tap is pointing at: its items light
    /// up in the model.
    var highlightedPinID: UUID?

    /// What Object Measurements has picked, e.g. "2 faces" or "1 face, 1
    /// edge" — so a reading is never about something other than meant.
    var measurePickSummary: String? {
        guard measureType == .object, !measureItems.isEmpty else { return nil }
        var counts: [(String, Int)] = [("body", 0), ("face", 0), ("edge", 0), ("sketch shape", 0), ("point", 0)]
        for item in measureItems {
            let i: Int
            switch item.ref {
            case .body: i = 0
            case .face: i = 1
            case .edge: i = 2
            case .sketchEntity: i = 3
            case .point: i = 4
            }
            counts[i].1 += 1
        }
        return counts.filter { $0.1 > 0 }.map { name, n in
            n == 1 ? "1 \(name)" : "\(n) \(name == "body" ? "bodies" : name + "s")"
        }.joined(separator: ", ")
    }

    /// What the panel asks for while it has no reading.
    var measurePrompt: String {
        switch measureType {
        case .object:
            return measureItems.isEmpty
                ? "Tap a body, face, edge or sketch shape"
                : "Tap another item to compare"
        case .pointToPoint:
            return measurePoints.isEmpty ? "Tap two points to measure" : "Tap the second point"
        case .threePointAngle:
            return ["Tap the first arm's point", "Tap the corner", "Tap the second arm's point"][min(measurePoints.count, 2)]
        }
    }

    /// Notable points per body (world space), rebuilt when the body's mesh
    /// or placement changes.
    @ObservationIgnored
    var notablePointCache: [BodyID: (revision: UInt64, transform: Transform3D, points: [SIMD3<Double>])] = [:]

    struct FaceCenterKey: Hashable {
        var body: BodyID
        var revision: UInt64
        var translation: SIMD3<Double>
        var rotation: SIMD4<Double>
        var scale: Double
        var triangle: Int
        init(body: BodyID, revision: UInt64, transform: Transform3D, triangle: Int) {
            self.body = body
            self.revision = revision
            translation = transform.translation
            rotation = transform.rotation.vector
            scale = transform.scale
            self.triangle = triangle
        }
    }

    @ObservationIgnored
    var faceCenterCache: [FaceCenterKey: SIMD3<Double>] = [:]

    /// The body whose notable points are drawn as hints: the one under the
    /// pointer, or the one last tapped without landing on a point (touch).
    var measureHintBodyID: BodyID?
    var measureHintFaceCenter: SIMD3<Double>?

    // MARK: Moving a placed point

    @ObservationIgnored
    var measureDragIndex: Int?

    // MARK: - Selection info bar (spec §16.3: selection info at screen bottom)

    struct MeasurementRow: Identifiable {
        /// How useful a row is as the ONE reading a folded info bar shows
        /// (`keyReading(of:)`): lower ranks first.
        enum Rank: Int {
            /// A distance between two picked items.
            case pairDistance = 0
            /// An ordinary value (area, length, volume, angle…).
            case value = 1
            /// A count ("Edges", "Selected").
            case count = 2
        }
        let label: String
        let value: String
        var rank: Rank = .value
        var id: String { label }

        /// The distance kinds a two-item reading ranks first by.
        nonisolated static let pairDistanceKinds: Set<MeasureRow.Kind> =
            [.minDistance, .centralDistance, .parallelDistance]
        nonisolated static func rank(for kind: MeasureRow.Kind) -> Rank {
            pairDistanceKinds.contains(kind) ? .pairDistance : .value
        }

        /// The row a one-value summary shows: the best rank, first in
        /// order among equals; nil for no rows.
        nonisolated static func keyReading(of rows: [MeasurementRow]) -> MeasurementRow? {
            rows.enumerated().min { a, b in
                a.element.rank.rawValue != b.element.rank.rawValue
                    ? a.element.rank.rawValue < b.element.rank.rawValue : a.offset < b.offset
            }?.element
        }
    }

    /// "W × D × H unit" for a world box size, in the display unit (the
    /// info bar's and Measure's Bounds reading).
    static func formattedBounds(_ size: SIMD3<Double>) -> String {
        let u = AppSettings.shared.unit
        return String(
            format: "%.2f × %.2f × %.2f %@",
            u.display(fromMM: Double(size.x)),
            u.display(fromMM: Double(size.y)),
            u.display(fromMM: Double(size.z)), u.symbol)
    }

    var exactMetricsRevision: UInt64 = 0
    @ObservationIgnored var warmingExactMetrics: Set<String> = []
    @ObservationIgnored var failedExactMetrics: Set<String> = []

    /// Measurements for the current selection, shown in the bottom info strip.
    var selectionMeasurements: [MeasurementRow] {
        _ = session.changeCount
        _ = exactMetricsRevision
        // An Items-selected construction plane reads "1 plane".
        if selectedPlane != nil, selection.isEmpty, selectedSketchEntityIDs.isEmpty {
            return [MeasurementRow(label: L("Selected"), value: L("1 plane"), rank: .count)]
        }
        switch mode {
        case .idle where selection.isEmpty && selectedImage == nil:
            // Items selection survives Exit. Resolve its IDs against their
            // owners rather than activeSketch (which is nil in model mode).
            let entities = session.document.sketches.flatMap(\.entities).filter {
                selectedSketchEntityIDs.contains($0.id)
            }
            guard !entities.isEmpty else { return [] }
            let edges = entities.reduce(0) { count, entity in
                switch entity {
                case .rect: return count + 4
                case .polygon(_, _, _, let sides, _): return count + sides
                default: return count + 1
                }
            }
            return [
                MeasurementRow(label: L("Edges"), value: "\(edges)", rank: .count),
                MeasurementRow(label: entities.count == 1 ? L("Length") : L("Total Length"),
                    value: Self.formattedLength(entities.reduce(0.0) { $0 + MeasureKit.length(of: $1) })),
            ]
        case .faceSelected(let id):
            guard let context = toolContext,
                  let body = context.stepEdit == nil ? session.document.body(with: id) : faceToolSource(context)
            else { return [] }
            let area = MeasureKit.faceArea(
                body.render, triangles: context.faceTriangles, scale: body.transform.scale
            )
            // Profile loop is already in world scale (built with scale applied).
            let perimeter = MeasureKit.perimeter(of: context.profile.loop)
            let round = infoRows(key: "face-\(id.raw)-\(body.meshRevision)-\(context.faceTriangles.min() ?? -1)",
                                 only: [.radius, .diameter]) {
                [self.selectedFaceMeasureItem(body: body, triangles: context.faceTriangles)]
            }
            return [
                MeasurementRow(label: L("Area"), value: Self.formattedArea(area)),
                MeasurementRow(label: L("Perimeter"), value: Self.formattedLength(perimeter)),
            ] + round + quickFaceRows
        case .selected(let id), .editingPrimitive(let id):
            if selection.count > 1 {
                // Multi-selection (plan §B13): count + combined world bounds.
                let bodies = selection.compactMap { session.document.body(with: $0) }
                let (maybeBox, needsExact) = MeasureKit.cachedOrMeshBoundingBox(bodies: bodies)
                for body in needsExact { scheduleExactMetricsWarming(for: body) }
                guard let box = maybeBox else { return [] }
                let size = box.max - box.min
                // Two bodies: how far apart they are (spec §16.3).
                let apart = bodies.count == 2
                    ? infoRows(key: "bodies-" + bodies.map { "\($0.id.raw)-\($0.meshRevision)-\($0.transform.translation)-\($0.transform.rotation.vector)-\($0.transform.scale)" }
                                .joined(separator: "|"),
                               only: [.minDistance, .centralDistance]) { bodies.map { MeasureItem.body($0) } }
                    : []
                return [
                    MeasurementRow(label: L("Selected"), value: SelectionCountText.text(
                        edges: livePick.edgeCount, faces: livePick.faceCount, bodies: bodies.count) ?? "",
                                   rank: .count),
                    MeasurementRow(label: L("Bounds"), value: Self.formattedBounds(size)),
                ] + apart
            }
            guard let body = session.document.body(with: id) else { return [] }
            let (maybeBox, needsBounds) = MeasureKit.cachedOrMeshBoundingBox(bodies: [body])
            let (volume, needsVolume) = MeasureKit.cachedOrMeshVolume(of: body)
            if !needsBounds.isEmpty || needsVolume {
                scheduleExactMetricsWarming(for: body)
            }
            guard let box = maybeBox else { return [] }
            let size = box.max - box.min
            return [
                MeasurementRow(label: L("Volume"), value: Self.formattedVolume(volume)),
                MeasurementRow(label: L("Bounds"), value: Self.formattedBounds(size)),
            ]
        case .sketching:
            let entities = activeSketch?.entities.filter {
                selectedSketchEntityIDs.contains($0.id)
            } ?? []
            guard !entities.isEmpty else { return [] }
            let total = entities.reduce(0.0) { $0 + MeasureKit.length(of: $1) }
            var rows = [MeasurementRow(
                label: entities.count == 1 ? L("Length") : L("Total Length"),
                value: Self.formattedLength(total)
            )]
            if let sketch = activeSketch {
                // An arc's radius and central angle; two entities' angle and
                // minimum distance (sketch geometry is cheap: no cache).
                let items = entities.map { MeasureItem.sketchEntity($0, sketchID: sketch.id, plane: sketch.plane) }
                let kinds: Set<MeasureRow.Kind> = entities.count == 1
                    ? [.radius, .diameter, .angle] : [.angle, .minDistance]
                rows += MeasureQuery.rows(for: items.count <= 2 ? items : [], deltas: false)
                    .filter { kinds.contains($0.kind) && !($0.kind == .minDistance && $0.value < 1e-9) }
                    .map { MeasurementRow(label: $0.title, value: Self.formattedReading($0.value, quantity: $0.quantity),
                                          rank: MeasurementRow.rank(for: $0.kind)) }
            }
            // Two parallel lines: the readout adds the distance between them
            // ("2 edges  279,925.293 mm  22,558.0444 mm").
            if let distance = Self.parallelLineDistance(entities) {
                rows.append(MeasurementRow(label: L("Distance"), value: Self.formattedLength(distance),
                                           rank: .pairDistance))
            }
            return rows
        case .pickingBlendEdges:
            // Chamfer/Fillet pick (Phase E): edge count + total world length.
            guard !blendSelectedEdges.isEmpty else { return [] }
            let scale = blendBodyID
                .flatMap { session.document.body(with: $0)?.transform.scale } ?? 1
            let total = blendSelectedEdges.reduce(0.0) { $0 + Double($1.length) } * scale
            let count = blendSelectedEdgeCount
            return [
                MeasurementRow(label: L("Edges"), value: "\(count)", rank: .count),
                MeasurementRow(
                    label: count == 1 ? L("Length") : L("Total Length"),
                    value: Self.formattedLength(total)
                ),
            ]
        case .pickingShellFaces:
            // Shell pick (Phase E): open-face count while faces are toggled.
            guard !shellSelectedFaces.isEmpty else { return [] }
            return [
                MeasurementRow(label: L("Open Faces"), value: "\(shellSelectedFaces.count)", rank: .count),
            ]
        case .pickingDeleteFaces:
            guard !deleteFaceTargets.isEmpty else { return [] }
            return [
                MeasurementRow(label: L("Faces"), value: "\(deleteFaceTargets.count)", rank: .count),
            ]
        case .pickingReplaceFace:
            guard let face = replaceSourceFace else { return [] }
            var area = abs(Profile.signedArea(face.outline))
            for hole in face.holes { area -= abs(Profile.signedArea(hole)) }
            return [
                MeasurementRow(label: L("Face Area"),
                               value: Self.formatted(max(area, 0), unit: "mm²")),
            ]
        default:
            return []
        }
    }

    /// The info bar asks on every SwiftUI pass; a minimum distance can cost
    /// a kernel call, so a reading is kept until `key` (what is selected,
    /// at which mesh revision and place) changes.
    @ObservationIgnored
    var infoRowCache: (key: String, rows: [MeasurementRow])?

    // Unit-aware readouts (spec §17): the document stays mm; only display
    // converts. Reading `AppSettings.shared.unit` inside a view body is
    // Observation-tracked, so switching units re-renders every readout.

    // MARK: - Insert Image (plan §B10, spec §6.3)

    /// Selected inserted image; shows the gizmo + image bar while idle.
    var selectedImageID: InsertedImageID? {
        didSet { if oldValue != nil, selectedImageID == nil { dropCopyIfNothingCopyable() } }
    }

    /// Picked image bytes awaiting a plane tap (`.pickingImagePlane`).
    var pendingImageData: Data?

    /// New images size to this max dimension (mm), preserving aspect.
    nonisolated static let insertedImageMaxDimension = 50.0

    /// The selected image, while the editor is idle (other modes hide the
    /// image gizmo/bar without dropping the selection).
    var selectedImage: InsertedImage? {
        guard mode == .idle, let id = selectedImageID else { return nil }
        _ = session.changeCount
        return session.document.images.first { $0.id == id }
    }

    // MARK: Image editing (gizmo drag, size, opacity — UpdateImageCommand)

    /// Image snapshot at the start of a coalesced interaction (gizmo drag or
    /// opacity-slider scrub); the whole interaction is one undo step.
    var imageInteractionBaseline: InsertedImage?
    /// True once the interaction pushed its command (later edits amend it).
    var imageInteractionPerformed = false

    // MARK: - Items Manager folders (spec §11)

    var itemFolderTree: ItemFolderTree { ItemFolderTree(session.document.itemFolders) }

    // MARK: - Items Manager (spec §11)

    /// Construction plane selected from its Items row. Highlighted while
    /// idle; the next sketch tool starts on it (see `startSketch`).
    var selectedPlaneID: ConstructionPlaneID?

    /// The selected construction plane, while no tool owns the taps.
    var selectedPlane: ConstructionPlane? {
        guard mode.holdsMixedPick, let id = selectedPlaneID else { return nil }
        _ = session.changeCount
        return session.document.planes.first { $0.id == id }
    }

    /// "Zoom to": fit the camera to the item's world AABB.
    // MARK: Construction-axis item actions (spec §6.2)
    //
    // Axes stay OUT of `DocumentItemRef` on purpose, for the reason its own
    // comment gives about images: adding a case there ripples through every
    // exhaustive switch over it. Dedicated methods, like the image ones.

    /// 32×24 four-quadrant test PNG for the M3D_DEBUG_SEED_IMAGE hook —
    /// generated bytes, decodable by ImageIO, tiny enough to inline.
    nonisolated static let debugSeedImagePNG = Data(base64Encoded: [
        "iVBORw0KGgoAAAANSUhEUgAAACAAAAAYCAIAAAAUMWhjAAAANElEQVR42mN4VqFBEtKoeEYSYhi1",
        "YNSCUQtGLSDCAo0tUSShDydsSEKjFoxaMGrBqAVEIABHmai9SdsP8AAAAABJRU5ErkJggg==",
    ].joined()) ?? Data()

    // MARK: - Feature graph recording (Phase D, Task C2)

    // MARK: - History panel API (Phase D, Task C2)

    /// One row in the History panel; a projection of a `FeatureNode` plus its
    /// most-recent evaluation error.
    struct FeatureRow: Identifiable {
        let id: FeatureID
        var name: String
        var kindLabel: String
        var suppressed: Bool
        var hasError: Bool
        var errorText: String?
        /// Built, but not as asked (a loft that fell back to a mesh). Shown
        /// only when there is no error.
        var warningText: String? = nil
        /// True when this node sits at/after the rollback marker, so it is not
        /// evaluated (its bodies are absent). The History panel dims these rows.
        var isRolledBack: Bool = false
        /// False when a History filter (Variables, Isolated Items, Related to
        /// Selection) excludes the row; the panel skips it but keeps indices.
        var matchesFilter: Bool = true
        /// The node's `PatternSpec` when this is a `.pattern` row, else nil.
        /// The panel keys off this to show pattern-specific fields (count,
        /// spacing for linear, angle for circular). `angleDegrees` re-exposes
        /// `spec.totalAngle` (radians) in the panel's degree units.
        var patternSpec: PatternSpec?
        /// The largest Count the step may take (`patternMaxCount`).
        var patternMaxCount: Int = PatternKit.maxPatternResult
        /// The node's editable scalar parameters in display order — distance,
        /// angle, radius, thickness, factor, draft — empty for kinds with none
        /// (G8: every scalar a feature has is editable in its History row).
        var scalars: [FeatureScalar] = []
        /// The node's editable options — Bool toggles (symmetric, keep
        /// original) and choices (a boolean's type) — empty when it has none.
        var options: [FeatureOption] = []
        /// A tap on the row opens the step in its tool, so its expanded row
        /// shows no fields: the tool's window has them. False for a kind with
        /// no tool (`reopensInTool`), a skipped or rolled-back step, and one
        /// whose tool could not open.
        var opensInTool: Bool = false
        /// The expanded row has the step's fields: nothing else shows them,
        /// and the step is built. Past "Built to here" an edit would do
        /// nothing.
        var showsFields: Bool { !opensInTool && !isRolledBack }
        /// ⋯ offers "Edit Edges" and the like. Left out where a tap on the
        /// row does the same (`toolRepicksReferences`).
        var menuEditsReferences: Bool = true
        /// What the step worked on, in the row's secondary colour: the
        /// sketch, "3 edges", "2 tools", the body's name. Nil when nothing.
        var detail: String? = nil
        /// The step's main value with its unit ("10 mm", "90°", "×4"); nil,
        /// never "0", when it has none.
        var valueText: String? = nil
        /// The icon of the tool button that makes this kind of step.
        var glyph: ToolGlyph = .system(ToolGlyphs.primitive)

        /// True when this row edits a linear/circular pattern.
        var isPattern: Bool { patternSpec != nil }
        /// The inline count / spacing / angle fields. Not for a multi-direction
        /// linear step or an along-path step: those open in their tool instead.
        var showsPatternFields: Bool {
            isPattern && patternSpec?.directions == nil && patternSpec?.kind != .alongPath
        }
        /// Total instance count (incl. original), or nil for non-pattern rows.
        var patternCount: Int? { patternSpec?.count }
        /// A typed Count as the step will take it, so the field never shows
        /// a number the pattern does not have.
        func acceptedPatternCount(_ typed: Double) -> Int {
            min(PatternKit.quantity(typed), patternMaxCount)
        }
        /// Adjacent-center spacing (linear patterns), or nil otherwise.
        var patternSpacing: Double? { patternSpec?.spacing }
        /// First→last sweep in DEGREES (circular patterns), or nil otherwise.
        var patternAngleDegrees: Double? {
            patternSpec.map { $0.totalAngle * 180 / .pi }
        }
        /// True when the pattern is circular (angle field applies), false linear
        /// (spacing field applies); nil for non-pattern rows.
        var patternIsCircular: Bool? {
            patternSpec.map { $0.kind == .circular }
        }
    }

    /// One editable scalar of a feature, as the History row shows it.
    struct FeatureScalar: Identifiable, Equatable, Sendable {
        let key: FeatureScalarKey
        let label: String
        /// "mm", "°" or "×" — display only; the stored `Expr` is unit-free.
        let unit: String
        let value: Double
        var id: FeatureScalarKey { key }
    }

    /// Which scalar of a node an edit addresses. `primary` is the one
    /// `kind(_:replacingExpr:)` replaces (distance / angle / radius /
    /// setback / thickness / factor); `taperAngle` is the draft extrude's
    /// second scalar.
    enum FeatureScalarKey: String, Hashable, Sendable {
        case primary
        case taperAngle
        /// Revolve elevation (mm along the axis); 0 when the node has none.
        case elevation
        /// Face rotate: shown in degrees, stored in radians (the kernel's unit).
        case rotateAngle
        /// Sweep: degrees over the whole path.
        case twist
        /// Sweep: the section's size at the far end.
        case endScale
        /// Loft: how far each end's tangent reaches (not at G0).
        case loftStartMagnitude
        case loftEndMagnitude
    }

    /// One editable option of a feature, as the History row shows it: a
    /// Bool toggle or a choice among named alternatives.
    struct FeatureOption: Identifiable, Equatable, Sendable {
        enum Value: Equatable, Sendable {
            case toggle(Bool)
            case choice(selected: String, choices: [String])
        }
        let key: FeatureOptionKey
        let label: String
        let value: Value
        var id: FeatureOptionKey { key }
    }

    enum FeatureOptionKey: String, Hashable, Sendable {
        case symmetric
        case keepOriginal
        case booleanKind
        case sweepPosition
        case sweepOrientation
        case sweepCorner
        case loftPeriodic
        case loftStartContinuity
        case loftEndContinuity
    }

    static let booleanKindChoices: [(kind: BooleanKind, label: String)] = [
        (.union, L("Union")), (.subtract, L("Subtract")), (.intersect, L("Intersect")),
    ]

    // MARK: - Document variables (Phase D, Task B2 / spec §6.6)

    /// One row in the Variables panel: the variable's identity, editable
    /// name/expression, its resolved value, and any resolution error surfaced
    /// from `VariableTable.resolve`.
    struct VariableRow: Identifiable {
        let id: VariableID
        var name: String
        var expression: String
        var value: Double
        var hasError: Bool
        var errorText: String?
    }

    /// Whether the Variables panel is shown.
    var showVariablesPanel = false

    /// The ordered variable rows, derived from `document.variables` plus the
    /// per-variable errors from `VariableTable.resolve` (creation-order rule).
    var variableRows: [VariableRow] {
        _ = session.changeCount // re-derive when the document changes
        let errors = VariableTable.resolve(session.document.variables).errors
        return session.document.variables.map { v in
            let err = errors[v.id]
            return VariableRow(
                id: v.id,
                name: v.name,
                expression: v.expression,
                value: v.value,
                hasError: err != nil,
                errorText: err
            )
        }
    }

    /// Names of every document variable, for the pad's insert menu.
    var variableNames: [String] { session.document.variables.map(\.name) }

    /// Whether the History panel is shown beside the Items panel. Closing it
    /// lets go of the selected row.
    var showHistoryPanel = false {
        didSet { if !showHistoryPanel { historySelection = nil } }
    }

    /// The History row last tapped: highlighted and expanded. It outlives the
    /// tool it opened (Done or Cancel) and any edit, and goes with its node
    /// (delete, undo) or when the panel closes.
    var historySelection: FeatureID?
    /// The step whose tool could not open at the last row tap (its sketch or
    /// edges are gone): its row shows its values instead.
    var historyToolRefused: FeatureID?
    /// The body tool a History row just opened: the next change of
    /// `activeBodyTool` is that opening, not a switch by hand.
    var historyOpenedBodyTool: BodyTool?

    /// Hotkey / Command Search catalog (spec §8.4). Mutable because it tracks
    /// most-recently-used commands; `CommandShortcutsView` registers the
    /// chords and `runCommand(_:)` (CommandDispatch.swift) performs them.
    var commandRegistry = CommandRegistry()

    // MARK: - Command Search (spec §8.4)

    /// Whether the launcher panel is up. Set by `app.commandSearch` (X) and
    /// `app.commandSearchAlt` (⌘F) through `runCommand`.
    var commandSearchActive = false
    /// Seeds the launcher's field. Non-empty when a bare letter opened it
    /// under Single Key Action — the keystroke that opened the panel is also
    /// the first thing typed into it, which is the whole point of the setting.
    var commandSearchSeed = ""

    /// The ordered history rows, derived from the graph + last eval errors.
    var historyRows: [FeatureRow] {
        _ = session.changeCount // re-derive when the document changes
        let nodes = session.document.features.nodes
        let cut = session.document.features.rollbackIndex ?? nodes.count
        let editing = toolOutline?.editedStep
        let document = session.document
        let unit = AppSettings.shared.unit
        let sketchName: (SketchID) -> String? = { id in document.sketches.first { $0.id == id }?.name }
        let bodyName: (BodyID) -> String? = { id in document.body(with: id)?.name }
        return nodes.enumerated().map { index, node in
            let error = session.lastEvalErrors[node.id]
            let patternSpec: PatternSpec?
            if case let .pattern(_, spec, _, _) = node.kind { patternSpec = spec } else { patternSpec = nil }
            let opens = Self.reopensInTool(node.kind) && !node.suppressed && index < cut
                && historyToolRefused != node.id
            return FeatureRow(
                id: node.id,
                name: node.name,
                kindLabel: Self.kindLabel(node.kind),
                suppressed: node.suppressed,
                hasError: error != nil,
                errorText: error.map(Self.errorText),
                warningText: error == nil ? session.lastEvalWarnings[node.id] : nil,
                isRolledBack: index >= cut,
                matchesFilter: historyFilterMatches(node),
                patternSpec: patternSpec,
                patternMaxCount: patternSpec == nil ? PatternKit.maxPatternResult : patternMaxCount(node.id),
                // A step open in its tool: the window has these.
                scalars: editing == node.id ? [] : Self.scalars(of: node.kind),
                options: editing == node.id ? [] : Self.options(of: node.kind),
                opensInTool: opens,
                menuEditsReferences: !(opens && Self.toolRepicksReferences(node.kind)),
                detail: Self.historyDetail(node.kind, sketchName: sketchName, bodyName: bodyName),
                valueText: Self.historyValueText(node.kind, unit: unit),
                glyph: ToolGlyphs.glyph(for: node.kind)
            )
        }
    }

    // MARK: - History filters (spec §10.1)

    /// History ▸ Filter by: Variables, Isolated Items, Related to Selection.
    /// Several filters combine (a row must match every one that is on).
    nonisolated enum HistoryFilter: String, CaseIterable, Sendable {
        case variables, isolatedItems, relatedToSelection
        var title: String {
            switch self {
            case .variables: return L("Variables")
            case .isolatedItems: return L("Isolated Items")
            case .relatedToSelection: return L("Related to Selection")
            }
        }
    }

    var historyFilters: Set<HistoryFilter> = []

    // MARK: - Items visibility (Item menu)

    /// Tutorial Mode's echo of the last keyboard shortcut ("⌘C"); `id`
    /// changes on every press so a repeat re-animates.
    var keyEcho: (text: String, id: Int)?
    var keyEchoCounter = 0

    /// Bumped by Reveal in Items Sidebar; the Items sidebar (view state)
    /// opens when it changes.
    var itemsRevealRequest = 0

    /// The graph's rollback marker: the number of leading (active) nodes, or
    /// nil when every node is active (latest state). Nodes at/after this index
    /// are rolled back — not evaluated, their bodies removed.
    var rollbackIndex: Int? { session.document.features.rollbackIndex }

    /// Half-span long enough for temporary tool reference axes to run across
    /// the viewport on both sides.
    func referenceAxisHalfSpan(in scene: ViewportScene) -> Double {
        let sceneDiag: Double = if let bounds = scene.worldBounds {
            Double(simd_length(bounds.max - bounds.min))
        } else {
            0
        }
        return max(Self.defaultAxisLength(for: session.document) * 5.0, sceneDiag * 10.0, 2000.0)
    }

    /// Appends thin continuous 3D reference axes for tools that use a temporary
    /// axis (Revolve, Circular Pattern, Plane Through Edge at Angle).
    func appendToolReferenceAxes(into scene: inout ViewportScene) {
        let halfSpan = referenceAxisHalfSpan(in: scene)
        if let handle = revolveHandleState {
            let dir = simd_length(handle.axis) > 1e-9 ? simd_normalize(handle.axis) : nil
            if let dir {
                let mid = (handle.axisStart + handle.axisEnd) * 0.5
                scene.axes.append(AxisDrawable.reference(
                    start: SIMD3<Float>(mid - dir * halfSpan),
                    end: SIMD3<Float>(mid + dir * halfSpan)
                ))
            }
        }
        if isCircularPatternOpen,
           let state = circularPattern,
           (state.showsActiveRing || patternState?.circularRingDrag != nil),
           simd_length(state.axis) > 1e-9 {
            let dir = simd_normalize(state.axis)
            scene.axes.append(AxisDrawable.reference(
                start: SIMD3<Float>(state.center - dir * halfSpan),
                end: SIMD3<Float>(state.center + dir * halfSpan)
            ))
        }
        if let handle = planeAngleHandleState,
           simd_length(handle.axis) > 1e-9 {
            let dir = simd_normalize(handle.axis)
            scene.axes.append(AxisDrawable.reference(
                start: SIMD3<Float>(handle.center - dir * halfSpan),
                end: SIMD3<Float>(handle.center + dir * halfSpan)
            ))
        }
    }

}

// MARK: - Boolean intent mapping (Phase D, Task C2)

nonisolated extension BooleanKind {
    /// The parametric `BooleanIntent` op corresponding to this kernel boolean.
    var featureOp: BooleanIntent.Op {
        switch self {
        case .union: .union
        case .subtract: .subtract
        case .intersect: .intersect
        }
    }
}
