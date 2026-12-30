//
//  CameraTests.swift
//  modlr3dTests
//
//  A7: orthographic projection, standard-view poses, and orientation-cube
//  hit-testing.
//

import XCTest
import simd
@testable import modlr3d

@MainActor
final class CameraTests: XCTestCase {

    private let viewport = CGSize(width: 1024, height: 768)

    // MARK: - Zoom

    /// On the default isometric view (+Z up): +Z points straight up, +X points
    /// bottom-right, and +Y points top-right.
    func testDefaultIsometricWorldAxisScreenDirections() {
        let camera = TurntableCamera()
        let view = camera.viewMatrix
        let right = SIMD3(view.columns.0.x, view.columns.1.x, view.columns.2.x)
        let up = SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y)

        let xAxis = SIMD3<Float>(1, 0, 0)
        let yAxis = SIMD3<Float>(0, 1, 0)
        let zAxis = SIMD3<Float>(0, 0, 1)

        XCTAssertEqual(simd_dot(zAxis, right), 0, accuracy: 1e-5, "+Z has no horizontal tilt")
        XCTAssertGreaterThan(simd_dot(zAxis, up), 0.8, "+Z points straight up")
        XCTAssertGreaterThan(simd_dot(xAxis, right), 0, "+X points right")
        XCTAssertLessThan(simd_dot(xAxis, up), 0, "+X points down (bottom-right)")
        XCTAssertGreaterThan(simd_dot(yAxis, right), 0, "+Y points right")
        XCTAssertGreaterThan(simd_dot(yAxis, up), 0, "+Y points up (top-right)")
    }

    /// A design opens on a 1 mm grid that still follows the zoom.
    func testTheDefaultViewShowsAOneMillimetreGrid() {
        XCTAssertEqual(TurntableCamera().gridMinorSpacing(), 1)
    }

    /// `fit` sets distance directly, so a metre-scale model fits from beyond
    /// the old 2000 mm pinch cap — and a pinch-OUT then snapped the camera IN
    /// (a 1 m wheel jumped 1.29× closer on every zoom-out).
    func testPinchOutFromAFarFitNeverMovesCloser() {
        var camera = TurntableCamera()
        camera.fit(boundsMin: SIMD3(-500, 0, -500), boundsMax: SIMD3(500, 1000, 500))
        let fitted = camera.distance
        XCTAssertGreaterThan(fitted, 2000, "the scenario: a fit beyond the old cap")

        camera.zoom(scale: 0.8)   // fingers closing = zoom out
        XCTAssertEqual(camera.distance, fitted / 0.8, accuracy: 0.01)

        camera.zoom(scale: 2)     // zoom in still works from out here
        XCTAssertEqual(camera.distance, fitted / 0.8 / 2, accuracy: 0.01)
    }

    func testZoomOutStopsAtTheCeilingWithoutJumpingIn() {
        var camera = TurntableCamera()
        camera.distance = TurntableCamera.maxZoomDistance * 0.9
        camera.zoom(scale: 0.5)
        XCTAssertEqual(camera.distance, TurntableCamera.maxZoomDistance)

        camera.distance = TurntableCamera.maxZoomDistance * 2   // a fit past the ceiling
        camera.zoom(scale: 0.5)
        XCTAssertEqual(camera.distance, TurntableCamera.maxZoomDistance * 2,
                       "zooming out past the ceiling holds; it never pulls the camera in")
    }

    func testAnchoredZoomKeepsWorldPointUnderCursorFixed() {
        let anchor = CGPoint(x: 240, y: 180)
        let aspect = Float(viewport.width / viewport.height)
        for projection in [CameraProjection.perspective(fovY: TurntableCamera.defaultFovY), .orthographic] {
            var camera = TurntableCamera()
            camera.projection = projection
            let normal = simd_normalize(camera.target - camera.position)
            func hit(_ cam: TurntableCamera) -> SIMD3<Float> {
                let ray = cam.ray(through: anchor, viewportSize: viewport)
                let t = simd_dot(cam.target - ray.origin, normal) / simd_dot(ray.direction, normal)
                return ray.origin + ray.direction * t
            }
            let worldBefore = hit(camera)
            camera.zoom(scale: 1.8, around: anchor, viewportSize: viewport)
            let clip = camera.viewProjection(aspect: aspect) * SIMD4(worldBefore, 1)
            let screenX = (Double(clip.x / clip.w) + 1) / 2 * viewport.width
            let screenY = (1 - Double(clip.y / clip.w)) / 2 * viewport.height
            XCTAssertEqual(screenX, anchor.x, accuracy: 0.25, "\(projection) x")
            XCTAssertEqual(screenY, anchor.y, accuracy: 0.25, "\(projection) y")
        }
    }

    // MARK: - Fit

    /// The 40 × 24 mm mounting plate with its 4.5 mm boss (Z up).
    private let plateMin = SIMD3<Float>(-20, -12, 0)
    private let plateMax = SIMD3<Float>(20, 12, 10.5)

    /// Largest |NDC| over the AABB's eight corners: ≤ 1 means all in frame.
    private func worstCornerNDC(_ camera: TurntableCamera, aspect: Float,
                                min lo: SIMD3<Float>, max hi: SIMD3<Float>) -> (x: Float, y: Float) {
        var worst = (x: Float(0), y: Float(0))
        for i in 0..<8 {
            let corner = SIMD3<Float>(i & 1 == 0 ? lo.x : hi.x,
                                      i & 2 == 0 ? lo.y : hi.y,
                                      i & 4 == 0 ? lo.z : hi.z)
            let clip = camera.viewProjection(aspect: aspect) * SIMD4(corner, 1)
            worst.x = max(worst.x, abs(clip.x / clip.w))
            worst.y = max(worst.y, abs(clip.y / clip.w))
        }
        return worst
    }

    /// Measured 2026-09-14 on the iPhone 17 Pro Max (440 × 956 pt): the
    /// vertical-only fit put the plate's corners at x = −109 and 562.
    func testFitOnAPortraitPhoneKeepsTheWholeModelInFrame() {
        let phone: Float = 440.0 / 956.0
        var before = TurntableCamera()
        before.fit(boundsMin: plateMin, boundsMax: plateMax)
        XCTAssertGreaterThan(worstCornerNDC(before, aspect: phone, min: plateMin, max: plateMax).x, 1,
                             "the scenario: a vertical-only fit overflows a portrait phone's width")

        var camera = TurntableCamera()
        camera.fit(boundsMin: plateMin, boundsMax: plateMax, aspect: phone)
        let worst = worstCornerNDC(camera, aspect: phone, min: plateMin, max: plateMax)
        XCTAssertLessThan(worst.x, 1)
        XCTAssertLessThan(worst.y, 1)
    }

    func testFitOnALandscapeViewportIsUnchanged() {
        var vertical = TurntableCamera()
        vertical.fit(boundsMin: plateMin, boundsMax: plateMax)
        for aspect: Float in [1, 4.0 / 3.0, 16.0 / 10.0] {
            var camera = TurntableCamera()
            camera.fit(boundsMin: plateMin, boundsMax: plateMax, aspect: aspect)
            XCTAssertEqual(camera.distance, vertical.distance, accuracy: 1e-4,
                           "aspect \(aspect): the vertical FOV already binds")
        }
        var unknown = TurntableCamera()
        unknown.fit(boundsMin: plateMin, boundsMax: plateMax, aspect: nil)
        XCTAssertEqual(unknown.distance, vertical.distance, "no laid-out viewport keeps the vertical fit")
    }

    func testOrthographicFitOnAPortraitPhoneKeepsTheModelInFrame() {
        let phone: Float = 440.0 / 956.0
        var camera = TurntableCamera()
        camera.projection = .orthographic
        camera.fit(boundsMin: plateMin, boundsMax: plateMax, aspect: phone)
        let worst = worstCornerNDC(camera, aspect: phone, min: plateMin, max: plateMax)
        XCTAssertLessThan(worst.x, 1)
        XCTAssertLessThan(worst.y, 1)
    }

    // MARK: - Phone palette safe area

    /// iPhone 17 Pro Max portrait; the tool palette spans x 14…79.
    private let phoneSize = CGSize(width: 440, height: 956)
    private let paletteFrame = CGRect(x: 14, y: 178, width: 65, height: 597)

    /// On-screen x range (points) of the AABB's corners, drawn with `offset`.
    private func cornerScreenX(_ camera: TurntableCamera, offset: SIMD2<Float>,
                               min lo: SIMD3<Float>, max hi: SIMD3<Float>) -> ClosedRange<Double> {
        let vp = camera.viewProjection(aspect: Float(phoneSize.width / phoneSize.height),
                                       centerOffset: offset)
        var xs: [Double] = []
        for i in 0..<8 {
            let corner = SIMD3<Float>(i & 1 == 0 ? lo.x : hi.x,
                                      i & 2 == 0 ? lo.y : hi.y,
                                      i & 4 == 0 ? lo.z : hi.z)
            let clip = vp * SIMD4(corner, 1)
            xs.append((Double(clip.x / clip.w) + 1) / 2 * phoneSize.width)
        }
        return xs.min()!...xs.max()!
    }

    func testPaletteSafeAreaCentresOnTheVisibleStrip() {
        let area = ViewportSafeArea.palette(at: paletteFrame, onRight: false, viewportSize: phoneSize)
        XCTAssertEqual(area, ViewportSafeArea(leading: 79))
        XCTAssertEqual(area.centerOffset(viewportSize: phoneSize).x, Float(79.0 / 440.0), accuracy: 1e-6)
        XCTAssertEqual(area.fitAspect(viewportSize: phoneSize) ?? 0, Float(361.0 / 956.0), accuracy: 1e-6)

        // Left-handed layout: the palette 14 pt off the right edge (x 361…426).
        let right = ViewportSafeArea.palette(at: paletteFrame.offsetBy(dx: 347, dy: 0), onRight: true,
                                             viewportSize: phoneSize)
        XCTAssertEqual(right, ViewportSafeArea(trailing: 79))
        XCTAssertEqual(right.centerOffset(viewportSize: phoneSize).x, Float(-79.0 / 440.0), accuracy: 1e-6)

        // Pushed inward by an open panel (x 332…397): framing into the 43 pt
        // left over would be worse than the overlap, so it covers nothing.
        XCTAssertEqual(ViewportSafeArea.palette(at: paletteFrame.offsetBy(dx: 318, dy: 0), onRight: false,
                                                viewportSize: phoneSize), ViewportSafeArea())
        XCTAssertEqual(ViewportSafeArea.palette(at: nil, onRight: false, viewportSize: phoneSize),
                       ViewportSafeArea())
    }

    /// Measured 2026-09-14 on the iPhone 17 Pro Max: Zoom to Fit put the
    /// plate's near corner at x 65, under the palette's edge at 79.
    func testFitIntoThePhoneSafeAreaKeepsThePlateClearOfThePaletteFromEveryView() {
        let area = ViewportSafeArea.palette(at: paletteFrame, onRight: false, viewportSize: phoneSize)
        let offset = area.centerOffset(viewportSize: phoneSize)

        var before = TurntableCamera()
        before.fit(boundsMin: plateMin, boundsMax: plateMax,
                   aspect: Float(phoneSize.width / phoneSize.height))
        XCTAssertLessThan(cornerScreenX(before, offset: .zero, min: plateMin, max: plateMax).lowerBound, 79,
                          "the scenario: a full-width fit reaches under the palette")

        var camera = TurntableCamera()
        camera.fit(boundsMin: plateMin, boundsMax: plateMax, aspect: area.fitAspect(viewportSize: phoneSize))
        // The shift keeps the target — the model's centre — mid-strip, so every
        // orientation stays clear, not only the one it was fitted at.
        for view in StandardView.allCases {
            let xs = cornerScreenX(view.applied(to: camera), offset: offset, min: plateMin, max: plateMax)
            XCTAssertGreaterThan(xs.lowerBound, 79, view.rawValue)
            XCTAssertLessThan(xs.upperBound, 440, view.rawValue)
        }
    }

    /// Taps must land on what was drawn: the ray through a point projected
    /// with the shift passes back through it, perspective and ortho.
    func testPickingThroughAShiftedProjectionHitsWhatItDrew() {
        let offset = SIMD2<Float>(Float(79.0 / 440.0), 0)
        let aspect = Float(phoneSize.width / phoneSize.height)
        for projection in [CameraProjection.perspective(fovY: TurntableCamera.defaultFovY), .orthographic] {
            var camera = TurntableCamera()
            camera.projection = projection
            let world = SIMD3<Float>(1.5, 0.8, -2)
            let clip = camera.viewProjection(aspect: aspect, centerOffset: offset) * SIMD4(world, 1)
            let screen = CGPoint(x: (Double(clip.x / clip.w) + 1) / 2 * phoneSize.width,
                                 y: (1 - Double(clip.y / clip.w)) / 2 * phoneSize.height)
            let ray = camera.ray(through: screen, viewportSize: phoneSize, centerOffset: offset)
            let along = simd_dot(world - ray.origin, ray.direction)
            XCTAssertLessThan(simd_length(world - ray.origin - ray.direction * along), 1e-2, "\(projection)")
        }
        // The target lands mid-strip: 79 + 361 / 2 = 259.5 pt.
        let camera = TurntableCamera()
        let clip = camera.viewProjection(aspect: aspect, centerOffset: offset) * SIMD4(camera.target, 1)
        XCTAssertEqual((Double(clip.x / clip.w) + 1) / 2 * phoneSize.width, 259.5, accuracy: 1e-3)
    }

    // MARK: - Orthographic projection

    func testOrthographicRaysAreParallel() {
        var camera = TurntableCamera()
        camera.projection = .orthographic

        let a = camera.ray(through: CGPoint(x: 100, y: 100), viewportSize: viewport)
        let b = camera.ray(through: CGPoint(x: 900, y: 700), viewportSize: viewport)

        // Parallel directions, distinct origins (rays slide on the near plane).
        XCTAssertGreaterThan(simd_dot(a.direction, b.direction), 0.9999)
        XCTAssertGreaterThan(simd_length(a.origin - b.origin), 0.1)
    }

    func testPerspectiveRaysDiverge() {
        let camera = TurntableCamera()
        let a = camera.ray(through: CGPoint(x: 100, y: 100), viewportSize: viewport)
        let b = camera.ray(through: CGPoint(x: 900, y: 700), viewportSize: viewport)
        XCTAssertLessThan(simd_dot(a.direction, b.direction), 0.999)
    }

    func testOrthographicCenterRayHitsTarget() {
        var camera = TurntableCamera()
        camera.target = SIMD3(1, 2, 3)
        camera.projection = .orthographic

        let center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        let ray = camera.ray(through: center, viewportSize: viewport)
        // The central ray runs down the view axis through the target.
        let toTarget = camera.target - ray.origin
        let along = simd_dot(toTarget, ray.direction)
        let miss = simd_length(toTarget - ray.direction * along)
        XCTAssertLessThan(miss, 1e-2)
        XCTAssertGreaterThan(along, 0)
    }

    func testOrthographicMatchesPerspectiveScaleAtTarget() {
        var camera = TurntableCamera()
        camera.elevation = 0
        camera.projection = .orthographic
        let aspect = Float(viewport.width / viewport.height)
        let projection = camera.projectionMatrix(aspect: aspect)
        // A point at the target depth, one frustum-half-height up, lands at
        // NDC y = 1 — same as the perspective frustum at that depth.
        let halfHeight = camera.distance * tan(camera.fovY * 0.5)
        let view = camera.viewMatrix
        let world = camera.target + SIMD3(0, 0, halfHeight)
        let eye = view * SIMD4(world, 1)
        var clip = projection * eye
        clip /= clip.w
        XCTAssertEqual(clip.y, 1, accuracy: 1e-3)
    }

    // MARK: - Standard views

    func testStandardViewPoses() {
        let camera = TurntableCamera()

        let front = StandardView.front.applied(to: camera)
        XCTAssertEqual(front.azimuth, 0, accuracy: 1e-6)
        XCTAssertEqual(front.elevation, 0, accuracy: 1e-6)

        let right = StandardView.right.applied(to: camera)
        XCTAssertEqual(right.azimuth, .pi / 2, accuracy: 1e-6)

        // Top/bottom look straight down / up (±90°) and
        // square the azimuth to the nearest quadrant (the default 36° → 0).
        let top = StandardView.top.applied(to: camera)
        XCTAssertEqual(top.elevation, TurntableCamera.elevationLimit, accuracy: 1e-6)
        XCTAssertEqual(top.azimuth, StandardView.nearestQuadrant(camera.azimuth), accuracy: 1e-6)
        let bottom = StandardView.bottom.applied(to: camera)
        XCTAssertEqual(bottom.elevation, -TurntableCamera.elevationLimit, accuracy: 1e-6)

        let iso = StandardView.isometric.applied(to: camera)
        XCTAssertEqual(iso.azimuth, .pi / 5, accuracy: 1e-6)
        XCTAssertEqual(iso.elevation, .pi / 7, accuracy: 1e-6)

        // Pose keeps target/distance/projection.
        XCTAssertEqual(front.target, camera.target)
        XCTAssertEqual(front.distance, camera.distance)
        XCTAssertEqual(front.projection, camera.projection)
    }

    // MARK: - Orientation cube

    func testCubeTapOutsideRectMisses() {
        let camera = TurntableCamera()
        XCTAssertNil(OrientationCube.hitPose(
            at: CGPoint(x: 10, y: 10), camera: camera, viewSize: viewport
        ))
    }

    func testCubeCenterTapFromFrontHitsFrontFace() {
        var camera = TurntableCamera()
        camera.azimuth = 0
        camera.elevation = 0

        let rect = OrientationCube.rect(in: viewport)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let pose = OrientationCube.hitPose(at: center, camera: camera, viewSize: viewport)
        XCTAssertNotNil(pose)
        // Head-on already: the +Z face keeps the pose.
        XCTAssertEqual(pose?.azimuth ?? -1, 0, accuracy: 1e-4)
        XCTAssertEqual(pose?.elevation ?? -1, 0, accuracy: 1e-4)
    }

    func testCubeCornerTapSnapsToCornerView() {
        var camera = TurntableCamera()
        camera.azimuth = 0
        camera.elevation = 0

        // From the front view the top-right cube corner (+1,+1,+1) projects
        // toward the rect's top-right; probe a diagonal offset inside the
        // corner zone (|x|,|y| ≈ 0.8 of the half extent on the +Z face).
        let rect = OrientationCube.rect(in: viewport)
        let point = CGPoint(
            x: rect.midX + rect.width * 0.23,
            y: rect.midY - rect.height * 0.23
        )
        guard let pose = OrientationCube.hitPose(at: point, camera: camera, viewSize: viewport) else {
            return XCTFail("Corner tap should hit the cube")
        }
        let cornerElevation = asin(1 / sqrt(3.0))
        XCTAssertEqual(Double(pose.elevation), cornerElevation, accuracy: 1e-3)
        XCTAssertEqual(pose.azimuth, .pi / 4, accuracy: 1e-3)
    }

    func testCubeHitPoseIsIdempotent() {
        // Snapping to a face, then tapping the cube center again, returns the
        // same pose (the face is now head-on).
        var camera = TurntableCamera() // default iso-ish pose
        let rect = OrientationCube.rect(in: viewport)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        guard let first = OrientationCube.hitPose(at: center, camera: camera, viewSize: viewport) else {
            return XCTFail("Center tap should hit the cube")
        }
        camera = first
        guard let second = OrientationCube.hitPose(at: center, camera: camera, viewSize: viewport) else {
            return XCTFail("Center tap should hit the cube after snapping")
        }
        XCTAssertEqual(second.azimuth, first.azimuth, accuracy: 1e-3)
        XCTAssertEqual(second.elevation, first.elevation, accuracy: 1e-3)
    }

    func testCubeSlabIntersection() {
        // Straight-on hit.
        let hit = OrientationCube.intersectCube(
            origin: SIMD3(0, 0, 4), direction: SIMD3(0, 0, -1)
        )
        XCTAssertEqual(hit?.z ?? 0, OrientationCube.halfExtent, accuracy: 1e-5)
        // Miss outside the slab.
        XCTAssertNil(OrientationCube.intersectCube(
            origin: SIMD3(3, 0, 4), direction: SIMD3(0, 0, -1)
        ))
    }

    // MARK: - Plan views end upright

    func testTopViewSquaresTheAzimuthToTheNearestQuadrant() {
        var cam = TurntableCamera()
        cam.azimuth = 36 * .pi / 180          // a stray orbit left the view rolled
        let top = StandardView.top.applied(to: cam)
        XCTAssertEqual(top.azimuth, 0, accuracy: 1e-6)
        XCTAssertEqual(top.elevation, TurntableCamera.elevationLimit, accuracy: 1e-6)
        cam.azimuth = 130 * .pi / 180
        XCTAssertEqual(StandardView.bottom.applied(to: cam).azimuth, .pi / 2, accuracy: 1e-6)
        cam.azimuth = -100 * .pi / 180
        XCTAssertEqual(StandardView.top.applied(to: cam).azimuth, -.pi / 2, accuracy: 1e-6)
    }

    /// Top is a true plan view: a vertical wall projects to a line (no
    /// sliver of its side), and the view matrix stays finite at 90°.
    func testTopViewLooksStraightDownWithAFiniteViewMatrix() {
        for azimuth: Float in [0, .pi / 2, .pi, -.pi / 2] {
            var camera = TurntableCamera()
            camera.azimuth = azimuth
            camera.projection = .orthographic
            let top = StandardView.top.applied(to: camera)
            let vp = top.viewProjection(aspect: 1.5)
            for c in 0..<4 { for r in 0..<4 { XCTAssertTrue(vp[c][r].isFinite) } }
            // The top and bottom of a vertical (Z) edge land on the same pixel.
            let a = vp * SIMD4<Float>(3, -2, 0, 1)
            let b = vp * SIMD4<Float>(3, -2, 10, 1)
            XCTAssertEqual(a.x / a.w, b.x / b.w, accuracy: 1e-5)
            XCTAssertEqual(a.y / a.w, b.y / b.w, accuracy: 1e-5)
        }
    }

    /// Below the pole the angle-derived up matches a fixed Z-up look-at.
    func testUpMatchesWorldYLookAtOffThePole() {
        var camera = TurntableCamera()
        camera.azimuth = 0.7; camera.elevation = 0.4
        let old = Matrices.lookAt(eye: camera.position, target: camera.target, up: SIMD3(0, 0, 1))
        let new = camera.viewMatrix
        for c in 0..<4 { for r in 0..<4 { XCTAssertEqual(old[c][r], new[c][r], accuracy: 1e-5) } }
    }

    // MARK: - Spin (roll about the line of sight)

    private func screen(_ camera: TurntableCamera, _ p: SIMD3<Float>) -> SIMD2<Float> {
        let c = camera.viewProjection(aspect: 1) * SIMD4<Float>(p, 1)
        return SIMD2(c.x / c.w, c.y / c.w)
    }

    /// A positive roll turns the picture counter-clockwise: what sat at
    /// screen-right ends up at screen-top after 90°.
    func testPositiveRollTurnsThePictureCounterClockwise() {
        var camera = TurntableCamera()
        // Close enough that a 2 mm offset sits well off the centre.
        camera.distance = 12
        camera.azimuth = 0; camera.elevation = 0; camera.projection = .orthographic
        let point = SIMD3<Float>(2, 0, 0)
        let before = screen(camera, point)
        XCTAssertGreaterThan(before.x, 0.1)
        camera.roll = .pi / 2
        let after = screen(camera, point)
        XCTAssertEqual(after.x, 0, accuracy: 1e-5)
        XCTAssertEqual(after.y, before.x, accuracy: 1e-5)
    }

    /// In a spun view a drag still turns the model the way the finger moves.
    func testOrbitFollowsTheFingerInASpunView() {
        var level = TurntableCamera()
        level.azimuth = 0; level.elevation = 0; level.projection = .orthographic
        var spun = level
        spun.roll = .pi / 2
        let point = SIMD3<Float>(0.3, 0.2, 2)
        for drag in [CGSize(width: 6, height: 0), CGSize(width: 0, height: 6)] {
            var a = level, b = spun
            a.orbit(deltaPixels: drag, viewportSize: viewport)
            b.orbit(deltaPixels: drag, viewportSize: viewport)
            let moveLevel = screen(a, point) - screen(level, point)
            let moveSpun = screen(b, point) - screen(spun, point)
            let similarity = simd_dot(simd_normalize(moveLevel), simd_normalize(moveSpun))
            XCTAssertGreaterThan(similarity, 0.95, "drag \(drag)")
            XCTAssertEqual(b.roll, .pi / 2, "orbiting keeps the spin")
        }
    }

    /// Named views and cube snaps stand the picture upright again.
    func testNamedViewsAndCubeSnapsClearTheRoll() {
        var camera = TurntableCamera()
        camera.roll = 1.2
        XCTAssertEqual(StandardView.front.applied(to: camera).roll, 0)
        XCTAssertEqual(StandardView.top.applied(to: camera).roll, 0)
        XCTAssertEqual(OrientationCube.pose(lookingAlong: SIMD3(1, 0, 0), from: camera).roll, 0)
    }
}

final class StandardViewMatchingTests: XCTestCase {
    func testEveryStandardPoseMatchesItself() {
        let start = TurntableCamera()
        for view in StandardView.allCases {
            XCTAssertEqual(StandardView.matching(view.applied(to: start)), view)
        }
    }

    func testOrbitedCameraMatchesNothing() {
        var cam = StandardView.front.applied(to: TurntableCamera())
        cam.azimuth += 0.2
        XCTAssertNil(StandardView.matching(cam))
    }

    func testRolledCameraMatchesNothing() {
        var cam = StandardView.right.applied(to: TurntableCamera())
        cam.roll = 0.3
        XCTAssertNil(StandardView.matching(cam))
    }

    func testAzimuthWrapsAroundFullTurn() {
        var cam = StandardView.left.applied(to: TurntableCamera())
        cam.azimuth += 2 * .pi
        XCTAssertEqual(StandardView.matching(cam), .left)
    }
}
