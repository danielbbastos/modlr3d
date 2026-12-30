//
//  ViewportView.swift
//  modlr3d
//
//  SwiftUI wrapper for the Metal viewport. On-demand rendering: the view is
//  paused and redraws on setNeedsDisplay (gestures + scene updates).
//

import SwiftUI
import MetalKit

struct ViewportView: UIViewRepresentable {
    let viewModel: EditorViewModel
    /// The tool palette's frame (global coordinates) when the viewport should
    /// keep clear of it — on a phone, where it covers a sixth of the width.
    /// Nil frames against the whole viewport.
    var paletteFrame: CGRect? = nil
    var paletteOnRight = false

    func makeCoordinator() -> ViewportCoordinator {
        ViewportCoordinator(viewModel: viewModel)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero)
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        TouchKindTracker.install(on: view.window)
        context.coordinator.setDarkAppearance(context.environment.colorScheme == .dark)
        context.coordinator.sceneDidChange()
        context.coordinator.setPalette(frame: paletteFrame, onRight: paletteOnRight)
    }
}

@MainActor
final class ViewportCoordinator: NSObject, ViewportGestureDelegate, ViewportCameraControl, SpaceMouseTarget {
    let viewModel: EditorViewModel
    private(set) var renderer: Renderer?
    private let gestures = ViewportGestureController()
    private weak var view: MTKView?
    private var cameraAnimator: CameraAnimator?
    /// The camera the latest automatic opening fit produced. The attach-time
    /// fit runs before the view has a size or the palette has been measured,
    /// so each arriving re-fits — only while the camera is still exactly this
    /// one. Nil once the user moves it (or when no fit is owed).
    private var openingFit: TurntableCamera?
    /// The tool palette's frame (global coordinates, nil off a phone) and the
    /// safe area derived from it against the current bounds.
    private var paletteFrame: CGRect?
    private var paletteOnRight = false
    private var safeArea = ViewportSafeArea()

    init(viewModel: EditorViewModel) {
        self.viewModel = viewModel
        super.init()
        viewModel.cameraControl = self
        // A Pencil touch anywhere (a sketch handle included) marks the Pencil
        // as in use, so fingers go back to navigating.
        TouchKindTracker.onPencil = { [weak viewModel] in viewModel?.sawApplePencil = true }
    }

    /// Dark mode on or off for the viewport background. Also follows the
    /// view's own trait changes (a system switch while the app is open).
    func setDarkAppearance(_ dark: Bool) {
        if viewModel.darkCanvas != dark { viewModel.darkCanvas = dark }
        guard let renderer, renderer.darkAppearance != dark else { return }
        renderer.darkAppearance = dark
        view?.clearColor = dark
            ? MTLClearColor(red: 0.098, green: 0.098, blue: 0.098, alpha: 1)
            : MTLClearColor(red: 0.93, green: 0.94, blue: 0.96, alpha: 1)
        view?.setNeedsDisplay()
    }

    func attach(to view: MTKView) {
        guard let context = RenderContext() else {
            assertionFailure("Metal is unavailable")
            return
        }
        context.configure(view: view)
        #if DEBUG
        OpenTiming.mark("render context ready")
        #endif
        let renderer = Renderer(context: context)
        renderer.scene = viewModel.scene
        #if DEBUG
        OpenTiming.mark("renderer + scene built")
        #endif
        view.delegate = renderer
        self.renderer = renderer
        self.view = view
        setDarkAppearance(view.traitCollection.userInterfaceStyle == .dark)
        view.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self] (view: MTKView, _) in
            self?.setDarkAppearance(view.traitCollection.userInterfaceStyle == .dark)
        }
        cameraAnimator = CameraAnimator(renderer: renderer, view: view)
        gestures.attach(to: view, renderer: renderer)
        #if DEBUG
        OpenTiming.mark("viewport attached")
        #endif
        gestures.delegate = self

        // Keep the Look-at-Sketch affordance in sync with camera motion
        // (gestures and animated flights both move the camera).
        gestures.cameraChanged = { [weak self] in self?.cameraDidMove() }
        cameraAnimator?.cameraChanged = { [weak self] in self?.cameraDidMove() }
        // The viewport opened last takes the SpaceMouse (spec §7.5).
        SpaceMouseDriver.shared.target = self
        renderer.camera.projection = viewModel.orthographicEnabled
            ? .orthographic
            : .perspective(fovY: TurntableCamera.defaultFovY)

        // Strong capture on purpose: the coordinator can be torn down before
        // the parent view's onDisappear, but the renderer stays usable for
        // offscreen thumbnail capture as long as the view model lives.
        viewModel.thumbnailProvider = { renderer.makeThumbnailPNG() }
        viewModel.screenshotProvider = { width, height, transparent, showGrid in
            renderer.makeThumbnailPNG(
                width: width,
                height: height,
                transparentBackground: transparent,
                showGrid: showGrid
            )
        }

        if let bounds = renderer.scene.worldBounds {
            renderer.camera.fit(boundsMin: bounds.min, boundsMax: bounds.max, aspect: fitAspect)
            // The view is usually still .zero here and the palette unmeasured,
            // so this fit knows neither; it is redone as they land.
            openingFit = renderer.camera
        }

        // Re-publish the camera whenever the viewport is laid out or resized.
        // The MTKView starts at .zero and is sized afterwards, so every SwiftUI
        // overlay that projects world points evaluates once against an EMPTY
        // viewport and would stay stale — silently drawing nothing — until the
        // user happened to move the camera. This also covers rotation and
        // split-view resizes.
        renderer.viewportSizeChanged = { [weak self] in
            self?.updateSafeArea()   // the palette's share of the width moved too
            self?.refitIfStillOpening()
            self?.cameraDidMove()
        }
        cameraDidMove()
    }

    func sceneDidChange() {
        renderer?.scene = viewModel.scene
        view?.setNeedsDisplay()
    }

    private func ray(at point: CGPoint) -> Ray? {
        guard let renderer, let view else { return nil }
        return renderer.camera.ray(through: point, viewportSize: view.bounds.size,
                                   centerOffset: renderer.centerOffset)
    }

    // MARK: - ViewportGestureDelegate

    private var gizmoDrag: GizmoDragSession?
    private var dragStartPoint: CGPoint = .zero

    /// World units per screen point at the camera target depth — converts
    /// screen drags for the head-on pull fallback and sketch pick tolerances
    /// (ViewportCameraControl.worldUnitsPerPoint).
    var worldUnitsPerPoint: Double { worldPerPoint }

    private var worldPerPoint: Double {
        guard let renderer, let view, view.bounds.height > 0 else { return 0.01 }
        let camera = renderer.camera
        return Double(2 * camera.distance * tan(camera.fovY * 0.5))
            / Double(view.bounds.height)
    }

    private var pullActive = false
    /// A drag scrubbing the legacy Rotate-Around-Axis angle (5° steps).
    private var rotateAxisDragActive = false
    /// A drag turning Rotate Around Axis's curved ring handle.
    private var rotateAroundAxisHandleDragActive = false
    /// A drag moving the section plane along its normal (spec §16.1).
    private var sectionDragActive = false
    /// A drag scrubbing the chamfer/fillet size on the edge arrow (spec §4.3).
    private var blendDragActive = false
    /// A drag scrubbing Shell's signed wall thickness on its face arrow.
    private var shellDragActive = false
    private var planeOffsetDragActive = false
    /// Plane Through Edge at Angle's ring, and the point of Plane Parallel to
    /// Face at Point with how far off its middle it was grabbed.
    private var planeAngleDragActive = false
    private var constructionPointDragActive = false
    private var constructionPointGrab = CGVector.zero
    /// A drag turning Revolve's ring arrow.
    private var revolveDragActive = false
    /// A drag turning Sweep's twist arrow (its tangent is `revolveDragTangent`).
    private var sweepTwistDragActive = false
    /// A loft end's magnitude arrow is being dragged, along this screen direction.
    private var loftMagnitudeDragActive = false
    private var linearPatternDragActive = false
    /// Unit screen direction of the dragged pattern arrow's axis.
    private var linearPatternDragAxis = CGVector(dx: 0, dy: -1)
    private var scaleArrowDragActive = false
    private var scalePivotDragActive = false
    private var circularPatternRingDragActive = false
    private var circularPatternCenterDragActive = false
    private var pathPatternDragActive = false
    /// Unit screen direction of Pattern – Along Path's initial tangent.
    private var pathPatternDragAxis = CGVector(dx: 1, dy: 0)
    private var loftArrowDirection = CGVector(dx: 0, dy: -1)
    /// The ring's tangent at the grabbed arrow, on screen (unit): the
    /// edge-on fallback measures the drag along it.
    private var revolveDragTangent = CGVector(dx: 1, dy: 0)
    /// A drag raising Revolve's elevation arrow along the axis.
    private var revolveLiftDragActive = false
    /// The axis' direction on screen at grab (unit): the end-on fallback
    /// measures the drag along it.
    private var revolveLiftDirection = CGVector(dx: 0, dy: -1)
    /// A drag uniformly scaling a selected face (Scale tool). The factor is the
    /// grab's distance from the gizmo centre over its distance at drag start.
    private var faceScaleDragActive = false
    private var faceScaleCenter: CGPoint = .zero
    private var faceScaleInitialDist: CGFloat = 1
    /// A ring drag rotating a selected face (Rotate tool). The gizmo session
    /// yields the signed angle; `faceRotateAxis` is the grabbed ring's world axis.
    private var faceRotateDragActive = false
    private var faceRotateAxis = SIMD3<Double>(0, 0, 1)
    /// A drag on the orientation cube orbiting the camera (spec §7.2): the
    /// universal orbit control, except while numeric entry owns input.
    private var cubeOrbitActive = false
    private var numericEditorBlockedCubeDrag = false
    private var lastCubeDragPoint: CGPoint = .zero

    /// Pivot-reposition drag: moving the gizmo, not the model. The grab point
    /// and the camera-facing plane it slides on are captured at drag start.
    private var pivotDragActive = false
    /// The drag started away from the crosshair: the gizmo follows the
    /// model surface under the finger instead of sliding with a grab offset.
    private var pivotDragOnSurface = false
    /// Snap radius, in points, to a corner of the triangle under the finger.
    private static let pivotSnapPoints: CGFloat = 18
    private var pivotDragOrigin = SIMD3<Float>.zero
    private var pivotDragGrab = SIMD3<Float>.zero
    private var pivotDragNormal = SIMD3<Float>(0, 0, 1)

    var gesturePrefersImmediatePointerClick: Bool { viewModel.prefersImmediatePointerClick }

    func gestureTapIsOnControl(at point: CGPoint) -> Bool {
        guard let button = viewModel.toolOptionsButton else { return false }
        return button.frame.insetBy(dx: -ToolOptionsButton.reach, dy: -ToolOptionsButton.reach).contains(point)
    }

    func gestureTapped(at point: CGPoint, shift: Bool, input: TapInputKind) {
        viewModel.tapShiftHeld = shift
        viewModel.tapInput = input
        // A Pencil tap counts as "the Pencil is in use" as much as a stroke:
        // from here on finger drags navigate instead of grabbing tool arrows.
        if input == .pencil { viewModel.sawApplePencil = true }
        defer {
            viewModel.tapShiftHeld = false
            viewModel.tapInput = .pointer
        }
        gestureTapped(at: point)
    }

    func gestureTapped(at point: CGPoint) {
        // Orientation cube first: taps on it never reach the model. A finger
        // lands on the nearest FACE (edges and corners under
        // a fingertip are ignored); the Pencil or a pointer can pick an edge (a 45° view)
        // or a corner (an isometric one).
        if let renderer, let view,
           let pose = OrientationCube.hitPose(
               at: point, camera: renderer.camera, viewSize: view.bounds.size,
               facesOnly: viewModel.tapInput == .finger
           ) {
            // A face defines the sketch plane and flattens, like a named view.
            let eye = pose.position - pose.target
            viewModel.enterStandardPlaneView(facing: SIMD3(Double(eye.x), Double(eye.y), Double(eye.z)))
            cameraAnimator?.animate(to: pose, duration: 0.4)
            return
        }
        if lightLinearPatternArrow(at: point) { return }
        if viewModel.isPickingSymmetryAxis || viewModel.isPickingSketchMirrorAxis, let ray = ray(at: point) {
            viewModel.handle(.tap(ray: ray))
            sceneDidChange()
            return
        }
        // Touch can arrive at Metal even when a projected SwiftUI control is
        // drawn above it. Dispatch the rectangle's scoped padlock before picks,
        // just as gizmo handles below dispatch before ordinary geometry.
        if viewModel.toggleRectangleCenterLock(at: point) {
            sceneDidChange()
            return
        }
        // Tapping the very centre arms the pivot: the dot becomes a crosshair
        // you drag to drop the whole control somewhere else (the model stays
        // put). Tapping it again puts the dot back.
        if hitsGizmoPivot(point) {
            viewModel.toggleGizmoReposition()
            sceneDidChange()
            return
        }
        // Armed pivot — "move the gizmo" mode: a tap anywhere drops the
        // gizmo there (on the model under the finger, snapped to a nearby
        // corner, else on the plane facing the camera). Dragging the small
        // crosshair alone was too hard on the iPad (Jason, 2026-09-14).
        if viewModel.gizmoRepositionArmed, let ray = ray(at: point),
           let world = gizmoPlacement(at: point, ray: ray) {
            viewModel.setGizmoPivot(world: world)
            sceneDidChange()
            return
        }
        // Tapping (not dragging) a gizmo handle opens exact numeric entry:
        // a distance on an arrow, an angle on a rotation ring.
        if let part = gizmoPart(at: point) {
            if part.isArrow {
                viewModel.beginAxisDistanceEntry(part)
                sceneDidChange()
                return
            }
            if part.isRing {
                viewModel.beginAngleEntry(part)
                sceneDidChange()
                return
            }
        }
        guard let ray = ray(at: point) else { return }
        viewModel.handle(.tap(ray: ray))
    }

    /// Project a gizmo-local offset to screen (local → world → screen), the
    /// same mapping `MoveGizmoOverlay` draws with. nil when no gizmo is up.
    private func gizmoProjector() -> ((SIMD3<Float>) -> CGPoint?)? {
        guard let renderer, let origin = viewModel.gizmoOrigin else { return nil }
        let scale = renderer.gizmoScale(origin: origin)
        let basis = viewModel.gizmoBasis
        return { [weak self] local in
            let world = origin + basis.world(local) * scale
            return self?.worldToScreenPoint(
                SIMD3(Double(world.x), Double(world.y), Double(world.z)))
        }
    }

    /// The camera's eye in gizmo-local units (see `GizmoSlab`).
    private func gizmoEyeLocal() -> SIMD3<Float>? {
        guard let renderer, let origin = viewModel.gizmoOrigin else { return nil }
        let eye = renderer.camera.position
        return MoveGizmoOverlay.eyeLocal(
            SIMD3(Double(eye.x), Double(eye.y), Double(eye.z)), origin: origin,
            scale: renderer.gizmoScale(origin: origin), basis: viewModel.gizmoBasis)
    }

    /// The gizmo handle under a screen tap — hit-tested against the SAME 2D
    /// anchors the overlay draws, so the flat handle a user sees is the target
    /// they grab (the old 3D-mesh capsule test no longer matched the visual).
    private func gizmoPart(at point: CGPoint) -> GizmoPart? {
        guard let project = gizmoProjector() else { return nil }
        // Rotate-a-face shows ONLY the rings: hit-test rings alone, so an
        // (invisible) axis/plane target near the centre can't win and suppress
        // the ring grab (which would drop the drag to a camera orbit).
        if viewModel.faceRotateActive {
            guard let ring = GizmoScreenLayout.hitTest(at: point, project: project, ringsOnly: true),
                  !MoveGizmoOverlay.isHiddenByPivot(ring, project: project, scale: false) else { return nil }
            return ring
        }
        var part = GizmoScreenLayout.hitTest(at: point, project: project)
        // A handle the centre dot covers is hidden, so it can't be grabbed.
        if let hidden = part, MoveGizmoOverlay.isHiddenByPivot(
            hidden, project: project, scale: viewModel.gizmoIsScale, eye: gizmoEyeLocal()) {
            part = nil
        }
        // A face translates, it doesn't rotate — ignore ring hits there so a
        // grab near the (hidden) arcs doesn't try to fold the solid.
        if let part, part.isRing, !viewModel.gizmoAllowsRotation { return nil }
        return part
    }

    /// Debug hook (M3D_GIZMO_DEBUG=1): trace which gizmo handle a drag grabbed
    /// and the world delta it produces, so a "that didn't move the way the
    /// handle said it would" report can be checked against the actual part.
    private func gizmoDebug(_ message: @autoclosure () -> String) {
        #if DEBUG
        // Read the environment ONCE — `ProcessInfo.environment` rebuilds a
        // dictionary on every access, and this is called per drag frame.
        if Self.gizmoDebugEnabled { print("[gizmo] " + message()) }
        #endif
    }

    #if DEBUG
    private static let gizmoDebugEnabled =
        ProcessInfo.processInfo.environment["M3D_GIZMO_DEBUG"] != nil
    #endif

    /// Where an armed gizmo goes for a touch at `point`: the model surface
    /// under it — snapped to the nearest corner of the hit triangle when one
    /// is within `pivotSnapPoints` on screen, so a box corner is easy to
    /// land on — else the plane facing the camera through the gizmo's
    /// current position.
    private func gizmoPlacement(at point: CGPoint, ray: Ray) -> SIMD3<Float>? {
        guard let renderer else { return nil }
        if let hit = HitTester.pickBody(ray: ray, in: renderer.scene),
           let drawable = renderer.scene.bodies.first(where: { $0.id == hit.bodyID }) {
            var best = hit.worldPoint
            var bestDistance = Self.pivotSnapPoints
            let mesh = drawable.renderMesh
            let base = hit.triangleIndex * 3
            if base >= 0, base + 2 < mesh.indices.count {
                for k in 0..<3 {
                    let index = Int(mesh.indices[base + k])
                    guard index < mesh.positions.count else { continue }
                    let w4 = drawable.modelMatrix * SIMD4(mesh.positions[index], 1)
                    let world = SIMD3(w4.x, w4.y, w4.z)
                    guard let s = worldToScreenPoint(
                        SIMD3(Double(world.x), Double(world.y), Double(world.z))) else { continue }
                    let d = hypot(s.x - point.x, s.y - point.y)
                    if d < bestDistance {
                        bestDistance = d
                        best = world
                    }
                }
            }
            return best
        }
        guard let origin = viewModel.gizmoOrigin else { return nil }
        let normal = simd_normalize(ray.direction)
        return ray.intersect(planePoint: origin, planeNormal: normal).map { ray.point(at: $0) }
    }

    /// True when `point` lands on the gizmo's centre pivot. The target grows
    /// once the pivot is armed — at that point dragging the control IS the
    /// gesture, so it should be easy to catch.
    private func hitsGizmoPivot(_ point: CGPoint) -> Bool {
        guard let project = gizmoProjector() else { return false }
        return GizmoScreenLayout.hitsPivot(
            at: point, armed: viewModel.gizmoRepositionArmed, project: project)
    }

    func gestureDoubleTapped(at point: CGPoint, input: TapInputKind) {
        // Double-tapping the orientation cube resets to the default view
        // (spec §7.2), like Views ▸ Isometric; a single tap snaps to the face,
        // edge or corner under it.
        if let renderer, let view,
           OrientationCube.hitPose(at: point, camera: renderer.camera, viewSize: view.bounds.size) != nil {
            viewModel.resetToDefaultView()
            return
        }
        // Two quick taps on an arrow are still taps on it, not on the empty
        // space behind it (which would fit the view).
        if lightLinearPatternArrow(at: point) { return }
        guard let ray = ray(at: point) else { return }
        viewModel.tapInput = input
        defer { viewModel.tapInput = .pointer }
        viewModel.handle(.doubleTap(ray: ray))
    }

    /// The tap the hold-to-select ring arms with.
    private let holdFeedback = UIImpactFeedbackGenerator(style: .medium)

    /// Touch radius round the drawn pull handle.
    private static let pullHandleTouchRadius: CGFloat = 46

    /// Touch radius round a draggable dot: smaller, since it sits on the
    /// model, where a drag beside it should still orbit.
    private static let pointHandleTouchRadius: CGFloat = 30

    /// True when the screen `point` lands within a touch-friendly radius of the
    /// drawn pull handle. The handle is an overlay drawn on top of the model,
    /// so the grab test is done in screen space at the same projected centre
    /// `ExtrudeGizmoOverlay` draws it at (not a world ray).
    private func hitsPullArrowScreen(point: CGPoint, arrow: PullArrowState) -> Bool {
        guard let handle = ExtrudeGizmoOverlay.handleScreenPoint(arrow, control: self) else { return false }
        return hypot(point.x - handle.x, point.y - handle.y) <= Self.pullHandleTouchRadius
    }

    /// The circular pattern Center dot under `point`, if within touch radius.
    private func hitsCircularPatternCenter(at point: CGPoint) -> Bool {
        guard let center = CircularPatternGizmoOverlay.centerScreenPoint(viewModel, control: self) else { return false }
        return hypot(point.x - center.x, point.y - center.y) <= Self.pullHandleTouchRadius * 0.75
    }

    /// The circular pattern curved ring arrow under `point`, nearest first.
    private func circularPatternRing(at point: CGPoint) -> (ringIndex: Int?, handle: RevolveHandleState)? {
        CircularPatternGizmoOverlay.ringScreenPoints(viewModel, control: self)
            .map { ($0.ringIndex, $0.handle, hypot(point.x - $0.point.x, point.y - $0.point.y)) }
            .filter { $0.2 <= Self.pullHandleTouchRadius }
            .min { $0.2 < $1.2 }
            .map { ($0.0, $0.1) }
    }

    /// The Rotate Around Axis curved ring arrow under `point`, if within touch radius.
    private func rotateAroundAxisHandle(at point: CGPoint) -> RevolveHandleState? {
        guard let hit = RotateAxisGizmoOverlay.handleScreenPoint(viewModel, control: self) else { return nil }
        return hypot(point.x - hit.point.x, point.y - hit.point.y) <= Self.pullHandleTouchRadius ? hit.handle : nil
    }

    /// The pattern arrow under `point`, nearest first, at the points
    /// `PatternGizmoOverlay` draws them.
    private func linearPatternArrow(at point: CGPoint) -> Int? {
        PatternGizmoOverlay.arrowScreenPoints(viewModel, control: self)
            .map { ($0.index, hypot(point.x - $0.point.x, point.y - $0.point.y)) }
            .filter { $0.1 <= Self.pullHandleTouchRadius }
            .min { $0.1 < $1.1 }?.0
    }

    /// True when `point` lands on Pattern – Along Path's Spacing drag arrow.
    private func hitsPathPatternArrow(at point: CGPoint) -> Bool {
        guard let arrow = PathPatternGizmoOverlay.arrowScreenPoint(viewModel, control: self) else { return false }
        return hypot(point.x - arrow.x, point.y - arrow.y) <= Self.pullHandleTouchRadius
    }

    /// Unit screen direction of Pattern – Along Path's initial tangent.
    private func pathPatternScreenAxis() -> CGVector {
        guard let origin = viewModel.pathPattern?.pathStartPoint,
              let axis = viewModel.pathPattern?.initialTangent,
              let a = worldToScreenPoint(origin),
              let b = worldToScreenPoint(origin + axis * max(worldPerPoint * 40, 1e-3)) else {
            return CGVector(dx: 1, dy: 0)
        }
        let dx = b.x - a.x, dy = b.y - a.y, len = hypot(dx, dy)
        return len > 1e-3 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 1, dy: 0)
    }

    /// Pattern – Linear: a tap on an arrow lights it, changing nothing else.
    /// False when the tool is closed or no arrow is under `point`.
    private func lightLinearPatternArrow(at point: CGPoint) -> Bool {
        guard viewModel.isLinearPatternOpen, let index = linearPatternArrow(at: point) else { return false }
        viewModel.activateLinearPatternArrow(index)
        sceneDidChange()
        return true
    }

    /// The unit screen direction of a pattern direction's axis (not the
    /// arrow's, which flips with the sign), for the head-on fallback.
    private func linearPatternScreenAxis(_ index: Int) -> CGVector {
        guard let centre = viewModel.linearPatternCentre,
              let axis = viewModel.linearPattern?.directions[index].axis,
              let a = worldToScreenPoint(centre),
              let b = worldToScreenPoint(centre + axis * max(worldPerPoint * 40, 1e-3)) else {
            return CGVector(dx: 0, dy: -1)
        }
        let dx = b.x - a.x, dy = b.y - a.y, len = hypot(dx, dy)
        return len > 1e-3 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 0, dy: -1)
    }

    /// World-mm drag component along a size arrow's on-screen direction
    /// (blend or shell) — positive when dragging the way the arrow points.
    private func arrowDragDelta(to point: CGPoint) -> Double {
        guard let arrow = viewModel.pullArrowState else { return 0 }
        let o = SIMD3<Double>(Double(arrow.origin.x), Double(arrow.origin.y), Double(arrow.origin.z))
        guard let p0 = worldToScreenPoint(o) else { return 0 }
        let d = simd_normalize(SIMD3<Double>(Double(arrow.direction.x),
                                             Double(arrow.direction.y),
                                             Double(arrow.direction.z)))
        var ux: CGFloat = 0, uy: CGFloat = -1
        if let p1 = worldToScreenPoint(o + d) {
            let dx = p1.x - p0.x, dy = p1.y - p0.y
            let len = (dx * dx + dy * dy).squareRoot()
            if len > 0.5 { ux = dx / len; uy = dy / len }
        }
        let dx = point.x - dragStartPoint.x
        let dy = point.y - dragStartPoint.y
        return Double(dx * ux + dy * uy) * worldPerPoint
    }

    /// Grabs the construction tool's picked point nearest `point`, if one is
    /// within a finger of it.
    private func beginConstructionDotDrag(at point: CGPoint) -> Bool {
        let dots = viewModel.constructionPointHandles.compactMap { handle in
            worldToScreenPoint(handle.position).map { (index: handle.index, at: $0) }
        }
        guard let dot = dots.min(by: {
            hypot(point.x - $0.at.x, point.y - $0.at.y) < hypot(point.x - $1.at.x, point.y - $1.at.y)
        }), hypot(point.x - dot.at.x, point.y - dot.at.y) <= Self.pointHandleTouchRadius,
           viewModel.beginConstructionPointDrag(index: dot.index) else { return false }
        constructionPointGrab = CGVector(dx: dot.at.x - point.x, dy: dot.at.y - point.y)
        constructionPointDragActive = true
        sceneDidChange()
        return true
    }

    /// The way a ring's arrow moves on screen as its angle grows (unit).
    private func ringTangentOnScreen(_ handle: RevolveHandleState) -> CGVector {
        let tip = handle.handlePoint + handle.tangent(atDegrees: handle.angle) * max(handle.radius * 0.05, 1e-6)
        guard let a = worldToScreenPoint(handle.handlePoint), let b = worldToScreenPoint(tip) else {
            return CGVector(dx: 1, dy: 0)
        }
        let dx = b.x - a.x, dy = b.y - a.y
        let len = hypot(dx, dy)
        return len > 1e-3 ? CGVector(dx: dx / len, dy: dy / len) : CGVector(dx: 1, dy: 0)
    }

    /// A Measure point is being dragged to another notable point.
    private var measurePointDragActive = false
    /// A selected spline's design point dragged outside sketch mode.
    private var modelSplineDragActive = false

    func gestureDragBegan(at point: CGPoint, isPencil: Bool, isFinger: Bool) -> Bool {
        TouchKindTracker.install(on: view?.window)
        dragStartPoint = point
        pullActive = false
        // Sizes typed in the options window count before a handle moves them.
        viewModel.commitPrimitiveDraft()
        if isPencil { viewModel.sawApplePencil = true }

        // Orientation cube = universal orbit control (spec §7.2): a drag that
        // STARTS on the cube orbits the camera in drawing modes, so the user can
        // always reorient even when a tool owns the rest of the viewport. (A
        // tap on the cube still snaps to that standard view — taps and drags
        // are separate gestures.)
        if let view, OrientationCube.rect(in: view.bounds.size).contains(point) {
            // Native numeric entry blocks cube dragging without committing or
            // dismissing its draft. Claim the gesture so it cannot fall through
            // to canvas orbit or drawing; restore normal cube input on release.
            if viewModel.editingDimension != nil {
                numericEditorBlockedCubeDrag = true
                return true
            }
            cubeOrbitActive = true
            lastCubeDragPoint = point
            return true
        }

        guard let ray = ray(at: point) else { return false }

        // Once a Pencil has been used, the Pencil uses tools and the finger
        // only navigates: a finger drag never grabs a pull arrow,
        // blend arrow, gizmo handle, section arrow or measure point — it
        // orbits. Finger-only users keep every handle.
        if isFinger && (viewModel.sawApplePencil || AppSettings.shared.drawWithApplePencilOnly) {
            return false
        }

        // Armed pivot ("move the gizmo" mode): ANY one-finger drag moves the
        // gizmo, not the model or the camera. Starting on the crosshair
        // slides it with the grab offset kept (fine adjustment, no jump);
        // starting anywhere else brings the gizmo under the finger and it
        // follows the model surface from there (`gizmoPlacement`).
        if viewModel.gizmoRepositionArmed, let origin = viewModel.gizmoOrigin {
            pivotDragActive = true
            pivotDragOnSurface = !hitsGizmoPivot(point)
            pivotDragOrigin = origin
            // Slide the pivot on the plane facing the camera through where it
            // sits now — the plain "drag it around on screen" behaviour.
            pivotDragNormal = simd_normalize(ray.direction)
            pivotDragGrab = ray.intersect(planePoint: origin, planeNormal: pivotDragNormal)
                .map { ray.point(at: $0) } ?? origin
            if pivotDragOnSurface, let world = gizmoPlacement(at: point, ray: ray) {
                viewModel.setGizmoPivot(world: world)
                sceneDidChange()
            }
            return true
        }

        // Measure: a drag that starts on a placed point moves it to another
        // notable point (spec §16.3: placed points are movable).
        if viewModel.beginMeasurePointDrag(ray: ray) {
            measurePointDragActive = true
            return true
        }

        // A selected spline's design point (outside sketch mode) drags it.
        if !viewModel.mode.isSketching, viewModel.beginModelSplineDesignDrag(ray: ray) {
            modelSplineDragActive = true
            return true
        }

        // Sketch mode: the Pencil draws, the finger navigates. A
        // finger drag after a Pencil was seen already returned above, so a
        // finger reaching here is a finger-only user, who draws with it.
        if viewModel.mode.isSketching {
            return viewModel.beginSketchStroke(ray: ray, isPencil: isPencil)
        }

        // Revolve: a drag starting on the ring's arrow turns it, one on the
        // axis arrow raises it (the nearer wins); any other drag orbits.
        if case .extruding = viewModel.mode, viewModel.toolOutline?.kind == .revolve {
            guard let handle = viewModel.revolveHandleState else { return false }
            func distance(_ p: CGPoint?) -> CGFloat {
                guard let p else { return .infinity }
                return hypot(point.x - p.x, point.y - p.y)
            }
            let ringDistance = distance(RevolveGizmoOverlay.handleScreenPoint(handle, control: self))
            let liftDistance = distance(RevolveGizmoOverlay.liftScreenPoint(handle, control: self))
            if liftDistance < ringDistance {
                guard liftDistance <= Self.pullHandleTouchRadius,
                      viewModel.beginRevolveLiftDrag(ray: ray) else { return false }
                revolveLiftDirection = CGVector(dx: 0, dy: -1)
                let tip = handle.liftPoint + handle.axis * max(handle.radius * 0.05, 1e-3)
                if let a = worldToScreenPoint(handle.liftPoint), let b = worldToScreenPoint(tip) {
                    let dx = b.x - a.x, dy = b.y - a.y
                    let len = hypot(dx, dy)
                    if len > 1e-3 { revolveLiftDirection = CGVector(dx: dx / len, dy: dy / len) }
                }
                revolveLiftDragActive = true
                return true
            }
            guard ringDistance <= Self.pullHandleTouchRadius,
                  viewModel.beginRevolveDrag(ray: ray) else { return false }
            revolveDragTangent = ringTangentOnScreen(handle)
            revolveDragActive = true
            return true
        }

        // Extruding: drags adjust the pull distance.
        if case .extruding = viewModel.mode {
            pullActive = viewModel.beginToolDrag(ray: ray)
            return pullActive
        }

        // Waiting for an axis tap: don't let a stray drag start a new pull.
        if case .pickingRevolveAxis = viewModel.mode {
            return false
        }

        // Sweep: a drag starting on the twist arrow turns it; any other
        // orbits, and taps go on picking the path.
        if case .pickingSweepPath = viewModel.mode {
            guard let handle = viewModel.sweepHandleState,
                  let grab = RevolveGizmoOverlay.handleScreenPoint(handle, control: self),
                  hypot(point.x - grab.x, point.y - grab.y) <= Self.pullHandleTouchRadius,
                  viewModel.beginSweepTwistDrag(ray: ray) else { return false }
            revolveDragTangent = ringTangentOnScreen(handle)
            sweepTwistDragActive = true
            return true
        }
        // Scale tool: drag the pivot dot to move it, or drag an arrow to scale;
        // anywhere else orbits.
        if viewModel.scaleTool != nil {
            // The nearer of the two: a scaled-down arrow sits close to the dot.
            let arrows = ScaleGizmoOverlay.arrowScreenPoints(viewModel, control: self)
            let arrowDistance = arrows.map { hypot(point.x - $0.point.x, point.y - $0.point.y) }.min() ?? .infinity
            if let pivotPoint = ScaleGizmoOverlay.pivotScreenPoint(viewModel, control: self),
               case let pivotDistance = hypot(point.x - pivotPoint.x, point.y - pivotPoint.y),
               pivotDistance <= Self.pullHandleTouchRadius, pivotDistance <= arrowDistance,
               viewModel.beginScalePivotDrag(ray: ray) {
                scalePivotDragActive = true
                sceneDidChange()
                return true
            }
            if let best = arrows.min(by: {
                hypot(point.x - $0.point.x, point.y - $0.point.y)
                    < hypot(point.x - $1.point.x, point.y - $1.point.y)
            }), hypot(point.x - best.point.x, point.y - best.point.y) <= Self.pullHandleTouchRadius,
               viewModel.beginScaleArrowDrag(axisIndex: best.index, ray: ray) {
                scaleArrowDragActive = true
                sceneDidChange()
                return true
            }
        }
        // Pattern – Linear: a drag starting on an arrow sets that direction's
        // distance; any other orbits.
        if viewModel.isLinearPatternOpen {
            guard let index = linearPatternArrow(at: point), let centre = viewModel.linearPatternCentre,
                  viewModel.beginLinearPatternDrag(
                    index, ray: ray, unit: Double(gizmoWorldScale(at: SIMD3<Float>(centre)))) else { return false }
            linearPatternDragAxis = linearPatternScreenAxis(index)
            linearPatternDragActive = true
            sceneDidChange()
            return true
        }
        // Pattern – Circular: drag the Center dot to move the pivot (snapped to
        // solid/shape key points, axes, solid surfaces, or the grid plane), or
        // drag any curved ring arrow to scrub the angle; any other drag orbits.
        if viewModel.isCircularPatternOpen {
            if hitsCircularPatternCenter(at: point),
               viewModel.beginCircularPatternCenterDrag() {
                circularPatternCenterDragActive = true
                sceneDidChange()
                return true
            }
            if let hit = circularPatternRing(at: point),
               let center = viewModel.circularPattern?.center,
               viewModel.beginCircularPatternRingDrag(
                hit.ringIndex, ray: ray,
                unit: Double(gizmoWorldScale(at: SIMD3<Float>(center))),
                eye: cameraEyePosition) {
                revolveDragTangent = ringTangentOnScreen(hit.handle)
                circularPatternRingDragActive = true
                sceneDidChange()
                return true
            }
            return false
        }
        // Pattern – Along Path: drag the Spacing arrow along the initial tangent;
        // any other drag orbits.
        if viewModel.isPathPatternOpen {
            guard hitsPathPatternArrow(at: point),
                  let origin = viewModel.pathPattern?.pathStartPoint,
                  viewModel.beginPathPatternDrag(
                    ray: ray, unit: Double(gizmoWorldScale(at: SIMD3<Float>(origin)))) else { return false }
            pathPatternDragAxis = pathPatternScreenAxis()
            pathPatternDragActive = true
            sceneDidChange()
            return true
        }
        // Loft: a drag starting on an end's arrow sets its magnitude; any
        // other orbits, and taps go on picking sections.
        if case .pickingLoftProfiles = viewModel.mode {
            var best: (side: LoftEndSide, handle: LoftEndHandle, distance: CGFloat)?
            for handle in viewModel.loftEndHandles {
                guard let grab = LoftGizmoOverlay.arrowScreenPoint(handle, control: self) else { continue }
                let d = hypot(point.x - grab.x, point.y - grab.y)
                if d <= Self.pullHandleTouchRadius, best == nil || d < best!.distance {
                    best = (handle.side, handle, d)
                }
            }
            guard let best, viewModel.beginLoftMagnitudeDrag(best.side, ray: ray) else { return false }
            loftArrowDirection = CGVector(dx: 0, dy: -1)
            if let tip = best.handle.tip, let direction = best.handle.direction,
               let a = worldToScreenPoint(tip),
               let b = worldToScreenPoint(tip + direction * max(best.handle.unit * 0.1, 1e-3)) {
                let dx = b.x - a.x, dy = b.y - a.y
                let len = hypot(dx, dy)
                if len > 1e-3 { loftArrowDirection = CGVector(dx: dx / len, dy: dy / len) }
            }
            loftMagnitudeDragActive = true
            return true
        }

        // Rotate Around Axis: drag the curved ring handle to scrub the angle;
        // dragging anywhere else orbits the camera normally.
        if viewModel.isRotateAroundAxisOpen {
            guard let handle = rotateAroundAxisHandle(at: point),
                  viewModel.beginRotateAroundAxisDrag(at: point, handle: handle) else {
                return false
            }
            rotateAroundAxisHandleDragActive = true
            sceneDidChange()
            return true
        }
        // Legacy Rotate Around Axis (sketch/plane): once the axis is set,
        // drags scrub the angle; before that (and for Translate/Align picks) drags orbit.
        if case .rotatingAroundAxis = viewModel.mode {
            rotateAxisDragActive = viewModel.beginRotateAxisDrag()
            return rotateAxisDragActive
        }
        if case .translating = viewModel.mode {
            return false
        }
        if case .aligning = viewModel.mode {
            return false
        }

        // Choosing a sketch plane: taps pick, drags orbit.
        if case .pickingSketchPlane = viewModel.mode {
            return false
        }

        // Choosing a section plane: taps pick, drags orbit.
        if case .pickingSectionPlane = viewModel.mode {
            return false
        }

        // Choosing a mirror plane: the same.
        if case .pickingMirrorPlane = viewModel.mode {
            return false
        }
        if case .pickingMirrorSource = viewModel.mode {
            return false
        }
        // A reopened Mirror step: taps set its plane, drags orbit.
        if case .editingMirrorStep = viewModel.mode {
            return false
        }

        // Offset Plane: once its reference is picked, grabbing the arrow
        // scrubs the distance and any other drag orbits; before that the
        // Section View arrow may still be dragged.
        if case .pickingPlaneReferences = viewModel.mode {
            if let arrow = viewModel.planeOffsetArrowState {
                guard hitsPullArrowScreen(point: point, arrow: arrow),
                      viewModel.beginPlaneOffsetDrag(ray: ray) else { return false }
                planeOffsetDragActive = true
                return true
            }
            // Through Edge at Angle's ring arrow, or the dot of a picked
            // point; any other drag orbits.
            if let handle = viewModel.planeAngleHandleState,
               let grab = RevolveGizmoOverlay.handleScreenPoint(handle, control: self),
               hypot(point.x - grab.x, point.y - grab.y) <= Self.pullHandleTouchRadius,
               viewModel.beginPlaneAngleDrag(ray: ray) {
                revolveDragTangent = ringTangentOnScreen(handle)
                planeAngleDragActive = true
                return true
            }
            if beginConstructionDotDrag(at: point) { return true }
            if viewModel.beginSectionDrag(ray: ray) {
                sectionDragActive = true
                return true
            }
            return false
        }
        // Construct ▸ Axis: the dot of a picked point; any other drag orbits.
        if case .pickingAxisReferences = viewModel.mode, beginConstructionDotDrag(at: point) {
            return true
        }

        // Section View active: a drag starting on the pull arrow moves the
        // plane along its normal; elsewhere orbits.
        if viewModel.beginSectionDrag(ray: ray) {
            sectionDragActive = true
            return true
        }

        // Chamfer/Fillet pick: grabbing the edge arrow scrubs the blend size
        // (drag into the body = bigger, §4.3); anywhere else orbits.
        if case .pickingBlendEdges = viewModel.mode {
            if let arrow = viewModel.pullArrowState,
               hitsPullArrowScreen(point: point, arrow: arrow),
               viewModel.beginBlendDrag() {
                blendDragActive = true
                return true
            }
            return false
        }

        // Shell pick: taps toggle open faces; grabbing the face arrow scrubs
        // the signed wall thickness; any other drag orbits.
        if case .pickingShellFaces = viewModel.mode {
            if let arrow = viewModel.pullArrowState,
               hitsPullArrowScreen(point: point, arrow: arrow),
               viewModel.beginShellDrag() {
                shellDragActive = true
                return true
            }
            return false
        }

        // Delete Face pick: taps toggle faces, drags orbit.
        if case .pickingDeleteFaces = viewModel.mode {
            return false
        }

        // Replace Face pick: taps pick the two faces, drags orbit.
        if case .pickingReplaceFace = viewModel.mode {
            return false
        }

        // Face selected: the normal-direction pull-arrow push/pulls the face
        // (checked first, unchanged). With Move armed, grabbing a gizmo handle
        // MOVES the face (shear); with Scale armed, grabbing a handle SCALES the
        // face about its centre (taper). A drag anywhere else orbits.
        if case .faceSelected = viewModel.mode {
            if let arrow = viewModel.pullArrowState,
               hitsPullArrowScreen(point: point, arrow: arrow),
               viewModel.beginToolDrag(ray: ray) {
                pullActive = true
                return true
            }
            if let renderer, let origin = viewModel.gizmoOrigin,
               let part = gizmoPart(at: point) {
                // Rotate: grabbing a ring rotates the face about that world axis
                // through the centre (an in-plane ring tilts, the normal twists).
                if viewModel.faceRotateActive, part.isRing {
                    let gizmo = GizmoState(
                        origin: origin, scale: renderer.gizmoScale(origin: origin),
                        highlighted: nil, basis: viewModel.gizmoBasis)
                    if let session = GizmoDragSession(part: part, gizmo: gizmo, ray: ray),
                       viewModel.beginFaceRotate() {
                        gizmoDrag = session
                        faceRotateAxis = SIMD3<Double>(session.axis)
                        faceRotateDragActive = true
                        viewModel.gizmoHighlight = part
                        viewModel.beginRingRotation(
                            part: part, startAngle: Double(session.ringStartAngle ?? 0))
                        return true
                    }
                    return false
                }
                // Scale: any handle grab starts a uniform scale keyed to the
                // grab's distance from the gizmo centre.
                if viewModel.gizmoIsScale {
                    if let center = worldToScreenPoint(
                        SIMD3(Double(origin.x), Double(origin.y), Double(origin.z))),
                       viewModel.beginFaceScale() {
                        faceScaleCenter = center
                        faceScaleInitialDist = max(
                            hypot(point.x - center.x, point.y - center.y), 12)
                        faceScaleDragActive = true
                        viewModel.gizmoHighlight = part   // light up the grabbed grip
                        return true
                    }
                    return false
                }
                let gizmo = GizmoState(
                    origin: origin,
                    scale: renderer.gizmoScale(origin: origin),
                    highlighted: nil,
                    basis: viewModel.gizmoBasis
                )
                if let session = GizmoDragSession(part: part, gizmo: gizmo, ray: ray) {
                    gizmoDrag = session
                    viewModel.gizmoHighlight = part
                    viewModel.beginMove()
                    return true
                }
            }
            // A reopened offset step never starts a sketch.
            if viewModel.isEditingOffsetFaceStep { return false }
            if viewModel.isFaceTranslateActive { return false }
            // Off the handles a Pencil drag sketches on the plane under it;
            // a finger drag orbits and the face stays put.
            return viewModel.beginSketchFromPencilDrag(ray: ray, isPencil: isPencil)
        }

        // Offer the drag to the gizmo when a body is selected. The part is
        // picked in SCREEN space (matching the 2D overlay); the drag math then
        // runs in 3D from that part.
        if let renderer, let origin = viewModel.gizmoOrigin,
           let part = gizmoPart(at: point) {
            let gizmo = GizmoState(
                origin: origin,
                scale: renderer.gizmoScale(origin: origin),
                highlighted: nil,
                basis: viewModel.gizmoBasis
            )
            if let session = GizmoDragSession(part: part, gizmo: gizmo, ray: ray) {
                gizmoDrag = session
                viewModel.gizmoHighlight = part
                viewModel.beginMove()
                if part.isRing {
                    viewModel.beginRingRotation(
                        part: part, startAngle: Double(session.ringStartAngle ?? 0))
                }
                gizmoDebug("grab \(part) at \(point)")
                return true
            }
        }
        // A reopened Move step: off its handles, drags orbit.
        if case .editingMoveStep = viewModel.mode {
            return false
        }

        // Body mode: a Pencil drag starts a sketch under the pen and draws.
        // A finger drag on a sketch region orbits. (It used to
        // push/pull the region into an extrude, which hijacked orbit drags
        // that started over a profile; extrude from a tap and the arrow
        // instead.)
        return viewModel.beginSketchFromPencilDrag(ray: ray, isPencil: isPencil)
    }

    func gestureDragChanged(at point: CGPoint) {
        if numericEditorBlockedCubeDrag { return }
        if measurePointDragActive {
            if let ray = ray(at: point), viewModel.moveMeasurePointDrag(ray: ray) { sceneDidChange() }
            return
        }
        if modelSplineDragActive {
            if let ray = ray(at: point) {
                viewModel.updateModelSplineDesignDrag(ray: ray)
                sceneDidChange()
            }
            return
        }
        if pivotDragActive {
            if pivotDragOnSurface {
                if let ray = ray(at: point), let world = gizmoPlacement(at: point, ray: ray) {
                    viewModel.setGizmoPivot(world: world)
                    sceneDidChange()
                }
                return
            }
            if let ray = ray(at: point),
               let t = ray.intersect(planePoint: pivotDragOrigin, planeNormal: pivotDragNormal) {
                // Carry the grab offset so the crosshair doesn't jump to the
                // fingertip on the first frame.
                viewModel.setGizmoPivot(
                    world: pivotDragOrigin + (ray.point(at: t) - pivotDragGrab))
                sceneDidChange()
            }
            return
        }
        if faceRotateDragActive {
            // Mutate the STORED session (not a copy): rotationDelta
            // accumulates its unwrapped total across frames.
            if let ray = ray(at: point),
               let angle = gizmoDrag?.rotationDelta(for: ray) {
                viewModel.updateFaceRotate(angle: Double(angle), axis: faceRotateAxis)
                sceneDidChange()
            }
            return
        }
        if faceScaleDragActive {
            let d = max(hypot(point.x - faceScaleCenter.x, point.y - faceScaleCenter.y), 1)
            let factor = min(max(Double(d / faceScaleInitialDist), 0.05), 20)
            viewModel.updateFaceScale(factor: factor)
            sceneDidChange()
            return
        }
        if cubeOrbitActive {
            guard let renderer, let view else { return }
            let delta = CGSize(
                width: point.x - lastCubeDragPoint.x,
                height: point.y - lastCubeDragPoint.y
            )
            lastCubeDragPoint = point
            renderer.camera.orbit(deltaPixels: delta, viewportSize: view.bounds.size)
            cameraDidMove()
            view.setNeedsDisplay()
            return
        }
        guard let ray = ray(at: point) else { return }
        if viewModel.mode.isSketching {
            viewModel.updateSketchStroke(ray: ray)
            sceneDidChange()
            return
        }
        if rotateAxisDragActive {
            let screenDelta = Double(dragStartPoint.y - point.y) * worldPerPoint
            viewModel.updateRotateAxisDrag(screenDeltaWorld: screenDelta)
            sceneDidChange()
            return
        }
        if sectionDragActive {
            let screenDelta = Double(dragStartPoint.y - point.y) * worldPerPoint
            viewModel.updateSectionDrag(ray: ray, screenDeltaWorld: screenDelta)
            sceneDidChange()
            return
        }
        if blendDragActive {
            viewModel.updateBlendDrag(delta: arrowDragDelta(to: point))
            sceneDidChange()
            return
        }
        if shellDragActive {
            viewModel.updateShellDrag(delta: arrowDragDelta(to: point))
            sceneDidChange()
            return
        }
        if planeOffsetDragActive {
            let screenDelta = Double(dragStartPoint.y - point.y) * worldPerPoint
            viewModel.updatePlaneOffsetDrag(ray: ray, screenDeltaWorld: screenDelta)
            sceneDidChange()
            return
        }
        if planeAngleDragActive {
            let along = Double((point.x - dragStartPoint.x) * revolveDragTangent.dx
                               + (point.y - dragStartPoint.y) * revolveDragTangent.dy) * worldPerPoint
            viewModel.updatePlaneAngleDrag(ray: ray, screenAlong: along)
            sceneDidChange()
            return
        }
        if constructionPointDragActive {
            let dot = CGPoint(x: point.x + constructionPointGrab.dx, y: point.y + constructionPointGrab.dy)
            viewModel.updateConstructionPointDrag(ray: self.ray(at: dot) ?? ray)
            sceneDidChange()
            return
        }
        if revolveLiftDragActive {
            let along = Double((point.x - dragStartPoint.x) * revolveLiftDirection.dx
                               + (point.y - dragStartPoint.y) * revolveLiftDirection.dy) * worldPerPoint
            viewModel.updateRevolveLiftDrag(ray: ray, screenAlong: along)
            sceneDidChange()
            return
        }
        if revolveDragActive {
            let along = Double((point.x - dragStartPoint.x) * revolveDragTangent.dx
                               + (point.y - dragStartPoint.y) * revolveDragTangent.dy) * worldPerPoint
            viewModel.updateRevolveDrag(ray: ray, screenAlong: along)
            sceneDidChange()
            return
        }
        if scalePivotDragActive {
            viewModel.updateScalePivotDrag(ray: ray)
            sceneDidChange()
            return
        }
        if scaleArrowDragActive {
            viewModel.updateScaleArrowDrag(ray: ray)
            sceneDidChange()
            return
        }
        if linearPatternDragActive {
            let along = Double((point.x - dragStartPoint.x) * linearPatternDragAxis.dx
                               + (point.y - dragStartPoint.y) * linearPatternDragAxis.dy) * worldPerPoint
            viewModel.updateLinearPatternDrag(ray: ray, screenAlong: along)
            sceneDidChange()
            return
        }
        if circularPatternCenterDragActive {
            viewModel.updateCircularPatternCenterDrag(ray: ray)
            sceneDidChange()
            return
        }
        if circularPatternRingDragActive {
            let along = Double((point.x - dragStartPoint.x) * revolveDragTangent.dx
                               + (point.y - dragStartPoint.y) * revolveDragTangent.dy) * worldPerPoint
            viewModel.updateCircularPatternRingDrag(ray: ray, screenAlong: along)
            sceneDidChange()
            return
        }
        if rotateAroundAxisHandleDragActive {
            viewModel.updateRotateAroundAxisDrag(to: point)
            sceneDidChange()
            return
        }
        if pathPatternDragActive {
            let along = Double((point.x - dragStartPoint.x) * pathPatternDragAxis.dx
                               + (point.y - dragStartPoint.y) * pathPatternDragAxis.dy) * worldPerPoint
            viewModel.updatePathPatternDrag(ray: ray, screenAlong: along)
            sceneDidChange()
            return
        }
        if loftMagnitudeDragActive {
            let along = Double((point.x - dragStartPoint.x) * loftArrowDirection.dx
                               + (point.y - dragStartPoint.y) * loftArrowDirection.dy) * worldPerPoint
            viewModel.updateLoftMagnitudeDrag(ray: ray, screenAlong: along)
            sceneDidChange()
            return
        }
        if sweepTwistDragActive {
            let along = Double((point.x - dragStartPoint.x) * revolveDragTangent.dx
                               + (point.y - dragStartPoint.y) * revolveDragTangent.dy) * worldPerPoint
            viewModel.updateSweepTwistDrag(ray: ray, screenAlong: along)
            sceneDidChange()
            return
        }
        if pullActive {
            let screenDelta = Double(dragStartPoint.y - point.y) * worldPerPoint
            viewModel.updateToolDrag(ray: ray, screenDeltaWorld: screenDelta)
            sceneDidChange()
            return
        }
        guard let session = gizmoDrag else { return }
        if session.part.isRing {
            // Mutate the STORED session (not a copy): rotationDelta
            // accumulates its unwrapped total across frames.
            if let angle = gizmoDrag?.rotationDelta(for: ray) {
                viewModel.updateRotation(part: session.part, deltaRadians: angle)
                gizmoDebug("rotate \(session.part) pill=\(viewModel.rotationAngleLabel?.text ?? "-")")
                sceneDidChange()
            }
            return
        }
        guard let delta = session.translationDelta(for: ray) else { return }
        gizmoDebug("move \(session.part) delta \(delta)")
        // Arrows step by the grid size; the plane squares slide freely in
        // their plane (smooth placement).
        viewModel.updateMove(delta: session.part.isPlane ? delta : viewModel.gridSnappedMoveDelta(delta))
        sceneDidChange()
    }

    func gestureDragEnded(at point: CGPoint) {
        if numericEditorBlockedCubeDrag {
            numericEditorBlockedCubeDrag = false
            return
        }
        if measurePointDragActive {
            measurePointDragActive = false
            viewModel.endMeasurePointDrag()
            sceneDidChange()
            return
        }
        if modelSplineDragActive {
            modelSplineDragActive = false
            viewModel.endModelSplineDesignDrag()
            sceneDidChange()
            return
        }
        if pivotDragActive {
            pivotDragActive = false
            sceneDidChange()
            return
        }
        if faceRotateDragActive {
            faceRotateDragActive = false
            gizmoDrag = nil
            viewModel.gizmoHighlight = nil
            viewModel.endFaceRotate()
            sceneDidChange()
            return
        }
        if faceScaleDragActive {
            faceScaleDragActive = false
            viewModel.gizmoHighlight = nil
            viewModel.endFaceScale()
            sceneDidChange()
            return
        }
        if cubeOrbitActive {
            cubeOrbitActive = false
            return
        }
        if viewModel.mode.isSketching, let ray = ray(at: point) {
            viewModel.endSketchStroke(ray: ray)
            sceneDidChange()
            return
        }
        if rotateAxisDragActive {
            // Angle already applied live; commit happens via Apply/empty tap.
            rotateAxisDragActive = false
            sceneDidChange()
            return
        }
        if sectionDragActive {
            sectionDragActive = false
            viewModel.endSectionDrag()
            sceneDidChange()
            return
        }
        if blendDragActive {
            blendDragActive = false
            viewModel.endBlendDrag()
            sceneDidChange()
            return
        }
        if shellDragActive {
            shellDragActive = false
            viewModel.endShellDrag()
            sceneDidChange()
            return
        }
        if planeOffsetDragActive {
            planeOffsetDragActive = false
            viewModel.endPlaneOffsetDrag()
            sceneDidChange()
            return
        }
        if planeAngleDragActive {
            planeAngleDragActive = false
            viewModel.endPlaneAngleDrag()
            sceneDidChange()
            return
        }
        if constructionPointDragActive {
            constructionPointDragActive = false
            viewModel.endConstructionPointDrag()
            sceneDidChange()
            return
        }
        if revolveDragActive {
            revolveDragActive = false
            viewModel.endRevolveDrag()
            sceneDidChange()
            return
        }
        if scalePivotDragActive {
            scalePivotDragActive = false
            viewModel.endScalePivotDrag()
            sceneDidChange()
            return
        }
        if scaleArrowDragActive {
            scaleArrowDragActive = false
            viewModel.endScaleArrowDrag()
            sceneDidChange()
            return
        }
        if linearPatternDragActive {
            linearPatternDragActive = false
            viewModel.endLinearPatternDrag()
            sceneDidChange()
            return
        }
        if circularPatternCenterDragActive {
            circularPatternCenterDragActive = false
            viewModel.endCircularPatternCenterDrag()
            sceneDidChange()
            return
        }
        if circularPatternRingDragActive {
            circularPatternRingDragActive = false
            viewModel.endCircularPatternRingDrag()
            sceneDidChange()
            return
        }
        if rotateAroundAxisHandleDragActive {
            rotateAroundAxisHandleDragActive = false
            viewModel.endRotateAroundAxisDrag()
            sceneDidChange()
            return
        }
        if pathPatternDragActive {
            pathPatternDragActive = false
            viewModel.endPathPatternDrag()
            sceneDidChange()
            return
        }
        if loftMagnitudeDragActive {
            loftMagnitudeDragActive = false
            viewModel.endLoftMagnitudeDrag()
            sceneDidChange()
            return
        }
        if sweepTwistDragActive {
            sweepTwistDragActive = false
            viewModel.endSweepTwistDrag()
            sceneDidChange()
            return
        }
        if revolveLiftDragActive {
            revolveLiftDragActive = false
            viewModel.endRevolveLiftDrag()
            sceneDidChange()
            return
        }
        if pullActive {
            pullActive = false
            viewModel.endToolDrag()
            sceneDidChange()
            return
        }
        gizmoDrag = nil
        viewModel.gizmoHighlight = nil
        viewModel.endMove()
        sceneDidChange()
    }

    /// Press-and-hold arms a marquee in the passive modes; lifting in place is Select Through.
    func gestureHoldShouldBegin(at point: CGPoint, isFinger: Bool) -> Bool {
        guard viewModel.canHoldSelect else { return false }
        return !dragWouldGrabHandle(at: point, isFinger: isFinger)
    }

    /// Read-only mirror of the grab targets `gestureDragBegan` claims in the
    /// passive modes (.idle/.selected/.editingPrimitive/.faceSelected), so a
    /// hold never steals a handle drag. Keep in step with `gestureDragBegan`.
    /// A finger after a Pencil never grabs handles, so the hold may arm there.
    private func dragWouldGrabHandle(at point: CGPoint, isFinger: Bool) -> Bool {
        if let view, OrientationCube.rect(in: view.bounds.size).contains(point) { return true }
        if isFinger && (viewModel.sawApplePencil || AppSettings.shared.drawWithApplePencilOnly) { return false }
        if viewModel.gizmoRepositionArmed, viewModel.gizmoOrigin != nil { return true }
        if let ray = ray(at: point) {
            if viewModel.measurePointHit(ray: ray) != nil { return true }
            if viewModel.modelSplineDesignHit(ray: ray) { return true }
            if viewModel.sectionArrowHit(ray: ray) != nil { return true }
        }
        if case .faceSelected = viewModel.mode,
           let arrow = viewModel.pullArrowState,
           hitsPullArrowScreen(point: point, arrow: arrow) { return true }
        if viewModel.gizmoOrigin != nil, gizmoPart(at: point) != nil { return true }
        if viewModel.isLinearPatternOpen, linearPatternArrow(at: point) != nil { return true }
        if viewModel.isCircularPatternOpen,
           hitsCircularPatternCenter(at: point) || circularPatternRing(at: point) != nil { return true }
        if viewModel.isRotateAroundAxisOpen, rotateAroundAxisHandle(at: point) != nil { return true }
        if viewModel.isPathPatternOpen, hitsPathPatternArrow(at: point) { return true }
        return false
    }

    func gestureHoldArmed(at point: CGPoint) {
        viewModel.armHoldSelect(at: SIMD2(Double(point.x), Double(point.y)))
        holdFeedback.impactOccurred()
    }

    func gestureHoldDragChanged(from start: CGPoint, to point: CGPoint) {
        if viewModel.marqueeState == nil {
            viewModel.beginHoldMarquee(at: SIMD2(Double(start.x), Double(start.y)))
        }
        // The marquee overlay is SwiftUI state — no Metal redraw needed.
        viewModel.updateMarquee(to: SIMD2(Double(point.x), Double(point.y)))
    }

    func gestureHoldEnded(at point: CGPoint, dragged: Bool, shiftHeld: Bool) {
        viewModel.disarmHoldSelect()
        if dragged {
            viewModel.updateMarquee(to: SIMD2(Double(point.x), Double(point.y)))
            viewModel.endMarquee(shiftHeld: shiftHeld) { [weak self] world in
                self?.worldToScreen(world)
            }
            sceneDidChange()
        } else if let ray = ray(at: point) {
            // A hold lifted in place: Select Through (spec §8.3).
            viewModel.presentSelectThrough(ray: ray)
        }
    }

    func gestureHoldCancelled() {
        viewModel.cancelHoldSelect()
    }

    /// Apple Pencil double-tap → undo the last action.
    func gesturePencilDoubleTapped() {
        viewModel.sawApplePencil = true
        if viewModel.session.undoStack.canUndo || viewModel.hasPendingRectangle {
            viewModel.undo()
            sceneDidChange()
        }
    }

    /// Pointer / Pencil hover → tap-built Line/Rectangle/Arc preview.
    func gestureHovered(at point: CGPoint?) {
        var hoverRay: Ray?
        if let point { hoverRay = ray(at: point) }
        viewModel.hoverRay = hoverRay
        let gridMoved = viewModel.updateHoveredSketchTile(ray: hoverRay)
        let measureHintsMoved = viewModel.updateMeasureHover(ray: hoverRay)
        if viewModel.updateLinePreview(ray: hoverRay) || gridMoved || measureHintsMoved {
            sceneDidChange()
        }
    }

    /// World→screen projection for AreaSelect membership tests; nil for
    /// points behind the camera. Matches the renderer camera exactly (same
    /// view/projection matrices, ortho included — clip.w stays 1 there).
    private func worldToScreen(_ world: SIMD3<Float>) -> SIMD2<Double>? {
        guard let renderer, let view else { return nil }
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        let camera = renderer.camera
        let viewPoint = camera.viewMatrix * SIMD4(world, 1)
        guard viewPoint.z < 0 else { return nil } // behind the camera
        let aspect = Float(size.width / size.height)
        let clip = camera.projectionMatrix(aspect: aspect, centerOffset: renderer.centerOffset) * viewPoint
        guard clip.w > 1e-9 else { return nil }
        let ndc = SIMD3(clip.x, clip.y, clip.z) / clip.w
        return SIMD2(
            (Double(ndc.x) + 1) / 2 * Double(size.width),
            (1 - Double(ndc.y)) / 2 * Double(size.height)
        )
    }

    // MARK: - ViewportCameraControl

    func fitScene() {
        guard let renderer else { return }
        var target = renderer.camera
        if let bounds = renderer.scene.worldBounds {
            target.fit(boundsMin: bounds.min, boundsMax: bounds.max, aspect: fitAspect)
        } else {
            target = TurntableCamera()
        }
        cameraAnimator?.animate(to: target)
    }

    func fitTo(bounds: (min: SIMD3<Float>, max: SIMD3<Float>)) {
        guard let renderer else { return }
        var target = renderer.camera
        target.fit(boundsMin: bounds.min, boundsMax: bounds.max, aspect: fitAspect)
        cameraAnimator?.animate(to: target)
    }

    /// Width / height of the strip the palette leaves visible (the whole
    /// viewport off a phone); nil before layout (the MTKView starts at
    /// .zero), where a fit falls back to the vertical FOV.
    private var fitAspect: Float? {
        guard let size = view?.bounds.size else { return nil }
        return safeArea.fitAspect(viewportSize: size)
    }

    /// Redo the opening fit with what it could not know at attach — the real
    /// size, then the palette's safe area — while the camera is still exactly
    /// where that fit left it. A camera the user has moved is never
    /// overridden; later resizes then keep the user's framing.
    private func refitIfStillOpening() {
        guard let opening = openingFit, let renderer, let aspect = fitAspect else { return }
        guard renderer.camera == opening, let bounds = renderer.scene.worldBounds else {
            openingFit = nil
            return
        }
        renderer.camera.fit(boundsMin: bounds.min, boundsMax: bounds.max, aspect: aspect)
        openingFit = renderer.camera
    }

    /// EditorView reports the palette's frame on every update (nil off a
    /// phone). The centre shift applies at once; the re-fit and the overlay
    /// re-publish wait a runloop turn, out of SwiftUI's view update.
    func setPalette(frame: CGRect?, onRight: Bool) {
        guard frame != paletteFrame || onRight != paletteOnRight else { return }
        paletteFrame = frame
        paletteOnRight = onRight
        guard updateSafeArea() else { return }
        DispatchQueue.main.async { [weak self] in
            self?.refitIfStillOpening()
            self?.cameraDidMove()
        }
    }

    /// Re-derive the safe area from the palette frame and the current bounds
    /// and hand its centre shift to the renderer — the one value drawing,
    /// picking (`ray(at:)`) and projecting (`worldToScreen`) all read, so
    /// they can never disagree. True when the shift changed.
    @discardableResult
    private func updateSafeArea() -> Bool {
        guard let renderer, let view else { return false }
        let size = view.bounds.size
        let local = paletteFrame.map { view.convert($0, from: nil) }
        safeArea = ViewportSafeArea.palette(at: local, onRight: paletteOnRight, viewportSize: size)
        let offset = safeArea.centerOffset(viewportSize: size)
        guard offset != renderer.centerOffset else { return false }
        renderer.centerOffset = offset
        view.setNeedsDisplay()
        return true
    }

    // MARK: - SpaceMouse (spec §7.5)

    func spaceMouseMove(_ motion: SpaceMouseNavigation.Motion, dt: Double) {
        guard let renderer, let view else { return }
        cameraAnimator?.stop()
        SpaceMouseNavigation.apply(motion, dt: dt, to: &renderer.camera, viewportSize: view.bounds.size)
        cameraDidMove()
        view.setNeedsDisplay()
    }

    func spaceMouseButton(_ action: SpaceMouseNavigation.ButtonAction) {
        switch action {
        case .fit: fitScene()
        case .view(let standard): animateToStandardView(standard)
        }
    }

    func animateToStandardView(_ standard: StandardView) {
        guard let renderer else { return }
        cameraAnimator?.animate(to: standard.applied(to: renderer.camera), duration: 0.4)
    }

    /// The spin arrows under the cube: turn the picture about the line of
    /// sight; positive is counter-clockwise.
    func orbit(deltaPixels: CGSize) {
        guard let renderer, let view else { return }
        renderer.camera.orbit(deltaPixels: deltaPixels, viewportSize: view.bounds.size)
        cameraDidMove()
        view.setNeedsDisplay()
    }

    func spinView(degrees: Double) {
        guard let renderer else { return }
        var target = renderer.camera
        // From where a running spin is headed, so quick taps add up.
        target.roll = (spinTarget ?? target.roll) + Float(degrees * .pi / 180)
        spinTarget = target.roll
        cameraAnimator?.animate(to: target, duration: 0.3)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            if self?.spinTarget == target.roll { self?.spinTarget = nil }
        }
    }
    private var spinTarget: Float?

    /// View ▸ Rotate View: turn the turntable by these angles. Elevation
    /// stays inside the turntable's ±90°.
    func rotateView(yawDegrees: Double, pitchDegrees: Double) {
        guard let renderer else { return }
        var target = renderer.camera
        target.azimuth += Float(yawDegrees * .pi / 180)
        target.elevation = min(max(target.elevation + Float(pitchDegrees * .pi / 180),
                                   -TurntableCamera.elevationLimit), TurntableCamera.elevationLimit)
        cameraAnimator?.animate(to: target, duration: 0.3)
    }

    /// View ▸ Nearest Ortho View: the standard view whose eye direction is
    /// closest to the current one.
    func animateToNearestOrthoView() {
        guard let renderer else { return }
        let camera = renderer.camera
        let eye = simd_normalize(camera.position - camera.target)
        let views = StandardView.allCases.filter { $0 != .isometric }
        guard let best = views.max(by: { a, b in
            let pa = a.applied(to: camera), pb = b.applied(to: camera)
            return simd_dot(simd_normalize(pa.position - pa.target), eye)
                < simd_dot(simd_normalize(pb.position - pb.target), eye)
        }) else { return }
        cameraAnimator?.animate(to: best.applied(to: camera), duration: 0.4)
    }

    /// View ▸ Field of View: a perspective angle, or orthographic at 0.
    func setFieldOfView(degrees: Double) {
        guard let renderer else { return }
        renderer.camera.setFieldOfView(degrees: degrees)
        view?.setNeedsDisplay()
        cameraDidMove()
    }

    var currentGridSpacing: Double {
        renderer?.camera.gridMinorSpacing(imperial: AppSettings.shared.unit.isImperial) ?? 1
    }

    /// Degrees between the camera eye-line and the plane normal (either side).
    private func offAngleDegrees(to plane: SketchPlane) -> Double {
        guard let renderer else { return 0 }
        let camera = renderer.camera
        let eyeOffset = camera.position - camera.target
        guard simd_length(eyeOffset) > 1e-6 else { return 0 }
        let eye = simd_normalize(eyeOffset)
        let n = plane.normal
        let normal = simd_normalize(SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z)))
        let alignment = min(abs(simd_dot(eye, normal)), 1)
        return Double(acos(alignment)) * 180 / .pi
    }

    /// Degrees between the eye-line and `direction`, signed by side: 180 from
    /// straight behind, where `offAngleDegrees(to:)` reads 0.
    private func offAngleDegrees(facing direction: SIMD3<Double>) -> Double {
        guard let renderer else { return 0 }
        let offset = renderer.camera.position - renderer.camera.target
        guard simd_length(offset) > 1e-6 else { return 0 }
        let eye = simd_normalize(SIMD3(Double(offset.x), Double(offset.y), Double(offset.z)))
        return acos(min(max(simd_dot(eye, direction), -1), 1)) * 180 / .pi
    }

    /// Show Normal to Sketch while sketching with the camera >10° off head-on.
    private func cameraDidMove() {
        let available: Bool
        if let plane = viewModel.activeSketch?.plane {
            let off = offAngleDegrees(to: plane)
            available = off > EditorViewModel.lookAtSketchThresholdDegrees
            viewModel.sketchCameraMoved(offAxisDegrees: off)
        } else {
            available = false
        }
        if viewModel.lookAtSketchAvailable != available {
            viewModel.lookAtSketchAvailable = available
        }
        if let planeView = viewModel.planeView {
            viewModel.planeViewCameraMoved(offAxisDegrees: offAngleDegrees(facing: planeView.facing))
        }
        // Let SwiftUI overlays that reproject world points (dimension labels,
        // plan §C2) re-run their layout as the camera moves.
        viewModel.cameraEpoch &+= 1
    }

    /// Degrees between the camera eye-line and `plane`'s normal — 0 head-on,
    /// 90 edge-on. Used by sketch entry to decide whether the current view is
    /// usable to draw in, and by the Normal to Sketch button's visibility.
    func offAxisDegrees(to plane: SketchPlane) -> Double {
        offAngleDegrees(to: plane)
    }

    var currentStandardView: StandardView? {
        renderer.flatMap { StandardView.matching($0.camera) }
    }

    var cameraEyePosition: SIMD3<Double>? {
        guard let renderer else { return nil }
        let eye = renderer.camera.position
        return SIMD3(Double(eye.x), Double(eye.y), Double(eye.z))
    }

    var cameraSide: SIMD3<Double>? { renderer.map { SIMD3<Double>($0.camera.side) } }

    func orientationCubeLabels() -> [OrientationCube.FaceLabel] {
        guard let renderer, let view else { return [] }
        return OrientationCube.faceLabels(
            camera: renderer.camera, viewSize: view.bounds.size)
    }

    func orientationCubeAxisLabels() -> [OrientationCube.FaceLabel] {
        guard let renderer, let view else { return [] }
        return OrientationCube.axisLabels(
            camera: renderer.camera, viewSize: view.bounds.size)
    }

    /// World→screen projection for SwiftUI overlays (dimension labels).
    /// Mirrors the private `worldToScreen`, taking Double world coordinates.
    func worldToScreenPoint(_ world: SIMD3<Double>) -> CGPoint? {
        guard let p = worldToScreen(SIMD3<Float>(Float(world.x), Float(world.y), Float(world.z)))
        else { return nil }
        return CGPoint(x: p.x, y: p.y)
    }

    func gizmoWorldScale(at origin: SIMD3<Float>) -> Float {
        renderer?.gizmoScale(origin: origin) ?? 1
    }

    func moveCameraHeadOn(to plane: SketchPlane) {
        moveCameraHeadOn(to: plane, fromFront: false)
    }

    func moveCameraHeadOn(to plane: SketchPlane, fromFront: Bool) {
        guard let renderer else { return }
        var target = renderer.camera
        let origin = plane.origin
        let originF = SIMD3<Float>(Float(origin.x), Float(origin.y), Float(origin.z))
        let n = plane.normal
        var normal = simd_normalize(SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z)))
        // Keep the camera on its current side of the plane.
        if !fromFront, simd_dot(normal, renderer.camera.position - originF) < 0 {
            normal = -normal
        }
        // Turntable angles that put the eye along the plane normal.
        target.elevation = min(
            max(asin(min(max(normal.z, -1), 1)), -TurntableCamera.elevationLimit),
            TurntableCamera.elevationLimit
        )
        // A horizontal plane keeps the current heading squared to a
        // quadrant: looking straight down, the azimuth is the screen roll.
        target.azimuth = (abs(normal.x) + abs(normal.y)) > 1e-5
            ? atan2(normal.x, -normal.y) : StandardView.nearestQuadrant(renderer.camera.azimuth)
        target.target = originF
        target.distance = max(renderer.camera.distance, 14)
        target.roll = 0
        cameraAnimator?.animate(to: target, duration: 0.4)
    }
}
