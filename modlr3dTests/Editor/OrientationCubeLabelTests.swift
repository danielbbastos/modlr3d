//
//  OrientationCubeLabelTests.swift
//  modlr3dTests
//
//  Spec §7.2 — standard-view names on the orientation cube. The names have to
//  agree with the Views menu (a cube that calls +Z "Back" while the menu flies
//  to it as "Front" is worse than no labels), sit ON the face they name, and
//  only appear for faces you could actually tap.
//

import XCTest
import simd
@testable import modlr3d

final class OrientationCubeLabelTests: XCTestCase {

    private let viewSize = CGSize(width: 1000, height: 800)

    private func camera(_ view: StandardView) -> TurntableCamera {
        var cam = TurntableCamera()
        cam.distance = 500
        return view.applied(to: cam)
    }

    private func labels(_ view: StandardView) -> [OrientationCube.FaceLabel] {
        OrientationCube.faceLabels(camera: camera(view), viewSize: viewSize)
    }

    // MARK: Naming agrees with the Views menu

    func testHeadOnViewsNameTheFaceTheyFlyTo() {
        for view in [StandardView.front, .back, .left, .right] {
            let names = labels(view).map(\.name)
            XCTAssertEqual(names.first, view.rawValue,
                           "\(view.rawValue) should be the most-facing label")
        }
    }

    func testTopViewNamesTop() {
        // Top/Bottom are true plan views.
        XCTAssertEqual(labels(.top).first?.name, "Top")
        XCTAssertEqual(labels(.bottom).first?.name, "Bottom")
    }

    func testEveryLabelNameIsAStandardView() {
        let valid = Set(StandardView.allCases.map(\.rawValue))
        for label in labels(.isometric) {
            XCTAssertTrue(valid.contains(label.name),
                          "\(label.name) is not a view the camera can fly to")
        }
    }

    // MARK: Which faces are named

    func testAHeadOnViewNamesOnlyTheFacingFace() {
        XCTAssertEqual(labels(.front).count, 1,
                       "the four side faces are edge-on and unreadable")
    }

    func testAnIsometricViewNamesTheThreeVisibleFaces() {
        let names = Set(labels(.isometric).map(\.name))
        XCTAssertEqual(names.count, 3, "a corner view shows exactly three faces")
        XCTAssertTrue(names.isSuperset(of: ["Top"]),
                      "an isometric looks down, so Top is one of them")
    }

    func testOppositeFacesAreNeverNamedTogether() {
        for view in StandardView.allCases {
            let names = Set(OrientationCube.faceLabels(
                camera: camera(view), viewSize: viewSize).map(\.name))
            for pair in [("Front", "Back"), ("Left", "Right"), ("Top", "Bottom")] {
                XCTAssertFalse(names.contains(pair.0) && names.contains(pair.1),
                               "\(pair) can't both face the camera in \(view.rawValue)")
            }
        }
    }

    // MARK: Placement

    func testLabelsLandInsideTheCubesOwnRect() {
        let rect = OrientationCube.rect(in: viewSize).insetBy(dx: -6, dy: -6)
        for view in StandardView.allCases {
            for label in OrientationCube.faceLabels(
                camera: camera(view), viewSize: viewSize) {
                XCTAssertTrue(rect.contains(label.point),
                              "\(label.name) at \(label.point) escaped the cube in \(view.rawValue)")
            }
        }
    }

    func testAHeadOnFaceIsLabelledAtTheCubesCentre() {
        let label = try? XCTUnwrap(labels(.front).first)
        let centre = OrientationCube.rect(in: viewSize).center
        XCTAssertEqual(label?.point.x ?? 0, centre.x, accuracy: 1)
        XCTAssertEqual(label?.point.y ?? 0, centre.y, accuracy: 1)
    }

    func testFacingFacesAreMoreOpaqueThanGrazingOnes() {
        // Level with Front and just above it: Top is grazing (facing ~0.26).
        let cam = orbit(azimuth: 0, elevation: 15)
        let sorted = OrientationCube.faceLabels(camera: cam, viewSize: viewSize)
            .sorted { $0.opacity > $1.opacity }
        XCTAssertEqual(sorted.count, 2)
        XCTAssertEqual(sorted.first?.name, "Front")
        XCTAssertEqual(sorted.first?.opacity ?? 0, 1, accuracy: 1e-9)
        XCTAssertGreaterThan(sorted.first?.opacity ?? 0, sorted.last?.opacity ?? 1,
                             "a face turning away fades out")
        for label in sorted {
            XCTAssertGreaterThan(label.opacity, 0)
            XCTAssertLessThanOrEqual(label.opacity, 1)
        }
    }

    // MARK: Printed on the face

    private func orbit(azimuth: Float, elevation: Float, roll: Float = 0) -> TurntableCamera {
        var cam = TurntableCamera()
        cam.distance = 500
        cam.azimuth = azimuth * .pi / 180
        cam.elevation = elevation * .pi / 180
        cam.roll = roll * .pi / 180
        return cam
    }

    private func face(_ name: String) -> (name: String, normal: SIMD3<Float>, up: SIMD3<Float>) {
        OrientationCube.faceNormals.first { $0.name == name }!
    }

    private func transform(_ name: String, _ cam: TurntableCamera) -> CGAffineTransform {
        let f = face(name)
        return OrientationCube.labelTransform(up: f.up, normal: f.normal, camera: cam)
    }

    private func assertIdentity(_ t: CGAffineTransform, _ message: String,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(t.a, 1, accuracy: 1e-4, message, file: file, line: line)
        XCTAssertEqual(t.b, 0, accuracy: 1e-4, message, file: file, line: line)
        XCTAssertEqual(t.c, 0, accuracy: 1e-4, message, file: file, line: line)
        XCTAssertEqual(t.d, 1, accuracy: 1e-4, message, file: file, line: line)
        XCTAssertEqual(t.tx, 0, message, file: file, line: line)
        XCTAssertEqual(t.ty, 0, message, file: file, line: line)
    }

    func testHeadOnFacesReadAtNaturalSize() {
        for view in [StandardView.front, .back, .left, .right] {
            assertIdentity(transform(view.rawValue, camera(view)), view.rawValue)
        }
        assertIdentity(transform("Top", orbit(azimuth: 0, elevation: 90)), "Top")
        assertIdentity(transform("Bottom", orbit(azimuth: 0, elevation: -90)), "Bottom")
    }

    func testIsometricNamesAreForeshortenedNotMirrored() {
        let cam = camera(.isometric)
        let eye = simd_normalize(cam.position - cam.target)
        let names = labels(.isometric)
        XCTAssertEqual(names.count, 3)
        for label in names {
            let t = label.transform
            let det = t.a * t.d - t.b * t.c
            XCTAssertGreaterThan(det, 0, "\(label.name) is mirrored")
            let facing = CGFloat(simd_dot(face(label.name).normal, eye))
            XCTAssertEqual(det, facing, accuracy: 1e-3, label.name)
        }
    }

    func testNamesNeverReadUpsideDown() {
        // Rolled too: the spin arrows turn the view 90° at a time.
        for roll: Float in [0, 90, -90, 180, 37] {
            for az in stride(from: 0, to: 360, by: 15) {
                for el in stride(from: -90, through: 90, by: 15) {
                    let cam = orbit(azimuth: Float(az), elevation: Float(el), roll: roll)
                    for f in OrientationCube.faceNormals {
                        let t = OrientationCube.labelTransform(up: f.up, normal: f.normal, camera: cam)
                        XCTAssertGreaterThanOrEqual(t.d, -1e-3, "\(f.name) az \(az) el \(el) roll \(roll)")
                    }
                }
            }
        }
    }

    func testASideNameSpunHalfwayRoundIsTurnedToReadUpright() {
        assertIdentity(transform("Front", orbit(azimuth: 0, elevation: 0, roll: 180)),
                       "Front spun 180° reads upright")
    }

    func testASideNameSpunAQuarterFollowsTheFaceUnturned() {
        // Neither way up is more upright, so the name stays as printed: the
        // two quarter turns read in opposite directions.
        let f = face("Front")
        let right: SIMD3<Float> = simd_cross(f.up, f.normal)
        var runs: [CGFloat] = []
        for roll: Float in [90, -90] {
            let cam = orbit(azimuth: 0, elevation: 0, roll: roll)
            let view = cam.viewMatrix
            let camUp = SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y)
            let t = transform("Front", cam)
            XCTAssertEqual(t.d, 0, accuracy: 1e-4)
            XCTAssertEqual(t.b, CGFloat(-simd_dot(right, camUp)), accuracy: 1e-4)
            runs.append(t.b)
        }
        XCTAssertEqual(abs(runs[0]), 1, accuracy: 1e-4)
        XCTAssertEqual(runs[0], -runs[1], accuracy: 1e-4)
    }

    func testTransformFollowsTheProjectedFace() {
        let cam = orbit(azimuth: 30, elevation: 40)
        let f = face("Top")
        let vp = OrientationCube.viewProjection(camera: cam, viewSize: viewSize)
        func screen(_ p: SIMD3<Float>) -> CGPoint {
            let clip = vp * SIMD4(p.x, p.y, p.z, 1)
            let x = CGFloat(clip.x / clip.w * 0.5 + 0.5) * viewSize.width
            let y = CGFloat(1 - (clip.y / clip.w * 0.5 + 0.5)) * viewSize.height
            return CGPoint(x: x, y: y)
        }
        let centre: SIMD3<Float> = f.normal
        let right: SIMD3<Float> = simd_cross(f.up, f.normal)
        let p0 = screen(centre)
        let p1 = screen(centre + right * 0.5)
        let dx: CGFloat = p1.x - p0.x
        let dy: CGFloat = p1.y - p0.y
        let v = CGPoint(x: 1, y: 0).applying(transform("Top", cam))
        let len: CGFloat = (dx * dx + dy * dy).squareRoot()
        let vlen: CGFloat = (v.x * v.x + v.y * v.y).squareRoot()
        let cross: CGFloat = (v.x * dy - v.y * dx) / (len * vlen)
        let dot: CGFloat = (v.x * dx + v.y * dy) / (len * vlen)
        XCTAssertEqual(cross, 0, accuracy: 1e-3)
        XCTAssertGreaterThan(dot, 0)
    }

    func testTopSeenFromBehindIsTurnedToReadUpright() {
        let cam = orbit(azimuth: 180, elevation: 90)
        let f = face("Top")
        let view = cam.viewMatrix
        let camRight = SIMD3(view.columns.0.x, view.columns.1.x, view.columns.2.x)
        let camUp = SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y)
        let right: SIMD3<Float> = simd_cross(f.up, f.normal)
        let rawD: Float = simd_dot(f.up, camUp)
        XCTAssertLessThan(rawD, 0, "unturned, Top would read upside down here")
        let t = transform("Top", cam)
        XCTAssertEqual(t.a, CGFloat(-simd_dot(right, camRight)), accuracy: 1e-4)
        XCTAssertEqual(t.b, CGFloat(simd_dot(right, camUp)), accuracy: 1e-4)
        XCTAssertEqual(t.c, CGFloat(simd_dot(f.up, camRight)), accuracy: 1e-4)
        XCTAssertEqual(t.d, CGFloat(-rawD), accuracy: 1e-4)
        assertIdentity(t, "Top from behind reads upright")
    }

    func testFaceLabelFitsInsideTheFlatFace() {
        let units: Float = 2 * OrientationCube.halfExtent * (1 - OrientationCube.bevel)
        let scale: CGFloat = OrientationCube.sizePoints / 2 / CGFloat(OrientationCube.orthoHalfExtent)
        let flat: CGFloat = CGFloat(units) * scale
        XCTAssertLessThan(OrientationCube.faceLabelWidth, flat)
        XCTAssertGreaterThan(OrientationCube.faceLabelWidth, 30)
    }

    // MARK: Degenerate input

    func testAZeroSizedViewportProducesNoLabels() {
        XCTAssertTrue(OrientationCube.faceLabels(
            camera: camera(.front), viewSize: .zero).isEmpty)
    }

    func testACameraSittingOnItsTargetProducesNoLabels() {
        var cam = camera(.front)
        cam.distance = 0
        XCTAssertTrue(OrientationCube.faceLabels(
            camera: cam, viewSize: viewSize).isEmpty,
            "with no eye direction there is no facing to compute")
    }

}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

// MARK: Light and dark palettes

final class OrientationCubePaletteTests: XCTestCase {

    private func contrast(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        OrientationCubePalette.contrast(a, b)
    }

    private let lamberts: [Float] = stride(from: 0, through: 1, by: 0.1).map { Float($0) }

    func testDarkPaletteKeepsTodaysValues() {
        let p = OrientationCubePalette.palette(dark: true)
        XCTAssertEqual(p.face, SIMD3(0.24, 0.245, 0.255))
        XCTAssertEqual(p.bevel, SIMD3(0.33, 0.335, 0.345))
        XCTAssertEqual(p.ambient, 0.72)
        XCTAssertEqual(p.diffuse, 0.45)
        XCTAssertEqual(p.outline, SIMD4(0.10, 0.105, 0.11, 1))
        let s = p.shade(.face, lambert: 0.5)
        XCTAssertEqual(s.x, 0.24 * (0.72 + 0.45 * 0.5), accuracy: 1e-6)
        XCTAssertEqual(s.w, 1)
        XCTAssertEqual(p.shade(.edge, lambert: 0.5).x, 0.33 * (0.72 + 0.45 * 0.5), accuracy: 1e-6)
        XCTAssertEqual(p.shade(.corner, lambert: 0.5), p.shade(.edge, lambert: 0.5))
    }

    func testLightCubeIsLightAndDarkCubeIsDark() {
        let light = OrientationCubePalette.palette(dark: false)
        let dark = OrientationCubePalette.palette(dark: true)
        for l in lamberts {
            for kind: OrientationCubeRenderer.Facet.Kind in [.face, .edge, .corner] {
                let ls = light.shade(kind, lambert: l)
                let ds = dark.shade(kind, lambert: l)
                // Every sRGB channel light (>= 0.6) or dark (<= 0.45).
                XCTAssertGreaterThanOrEqual(min(ls.x, ls.y, ls.z), 0.6, "lambert: \(l)")
                XCTAssertLessThanOrEqual(max(ds.x, ds.y, ds.z), 0.45, "lambert: \(l)")
                XCTAssertLessThanOrEqual(ls.x, 1)
            }
        }
    }

    func testContrastMatchesKnownRatios() {
        XCTAssertEqual(contrast(SIMD3(repeating: 0), SIMD3(repeating: 1)), 21, accuracy: 0.01)
        XCTAssertEqual(contrast(SIMD3(repeating: 1), SIMD3(repeating: 1)), 1, accuracy: 1e-5)
    }

    func testLabelInkContrastsWithShadedFace() {
        for dark in [true, false] {
            let p = OrientationCubePalette.palette(dark: dark)
            for l in lamberts {
                for kind: OrientationCubeRenderer.Facet.Kind in [.face, .edge] {
                    let s = p.shade(kind, lambert: l)
                    let bg = SIMD3(s.x, s.y, s.z)
                    // In dark appearance the ink is drawn at 0.92 opacity.
                    let alpha: Float = dark ? 0.92 : 1
                    let ink = p.labelInk * alpha + bg * (1 - alpha)
                    XCTAssertGreaterThanOrEqual(contrast(ink, bg), 4.5, "dark: \(dark) lambert: \(l)")
                }
            }
        }
    }

    func testLightFacesStayBrighterThanTheCanvasAndTheBevels() {
        let p = OrientationCubePalette.palette(dark: false)
        let canvas = Renderer.viewportBackground(dark: false).bottom
        for l in lamberts {
            let face = p.shade(.face, lambert: l), bevel = p.shade(.edge, lambert: l)
            XCTAssertGreaterThan(face.x, canvas.x, "lambert: \(l)")
            XCTAssertGreaterThan(face.x, bevel.x + 0.1, "lambert: \(l)")
        }
    }

    private let portrait = CGSize(width: 834, height: 1194)

    private func canvas(dark: Bool) -> SIMD3<Float> {
        let g = Renderer.viewportBackground(dark: dark)
        return OrientationCube.backgroundColor(
            top: SIMD3(g.top.x, g.top.y, g.top.z),
            bottom: SIMD3(g.bottom.x, g.bottom.y, g.bottom.z), viewSize: portrait)
    }

    private func behindCube(_ environment: VisualizationEnvironment) -> SIMD3<Float> {
        let lighting = VisualizationLighting(environment)
        return OrientationCube.backgroundColor(
            top: lighting.backgroundTop, bottom: lighting.backgroundBottom, viewSize: portrait)
    }

    private func worst(_ letters: [SIMD3<Float>], on background: SIMD3<Float>) -> Float {
        letters.map { contrast($0, background) }.min() ?? 0
    }

    func testAxisLettersFollowTheCanvas() {
        XCTAssertEqual(OrientationCubePalette.axisLetters(on: canvas(dark: false)),
                       OrientationCubePalette.deepAxisLetters)
        XCTAssertEqual(OrientationCubePalette.axisLetters(on: canvas(dark: true)),
                       OrientationCubePalette.brightAxisLetters)
        // The darker end of the canvas gradient: the harder one to read on.
        let g = Renderer.viewportBackground(dark: false).bottom
        XCTAssertGreaterThanOrEqual(
            worst(OrientationCubePalette.deepAxisLetters, on: SIMD3(g.x, g.y, g.z)), 4.5)
    }

    func testAxisLettersFollowVisualizesOwnBackground() {
        // Dark environments take the bright letters and light ones the deep
        // letters, whatever the app's appearance.
        for (name, bright) in [("Studio", false), ("Overcast", false), ("Warm Interior", false),
                               ("Sunset", true), ("Night", true)] {
            var environment = VisualizationEnvironment()
            environment.preset = name
            XCTAssertEqual(OrientationCubePalette.axisLetters(on: behindCube(environment)),
                           bright ? OrientationCubePalette.brightAxisLetters
                                  : OrientationCubePalette.deepAxisLetters, name)
        }
        var custom = VisualizationEnvironment()
        custom.background = .color
        custom.backgroundColor = SIMD3(0, 0, 0)
        XCTAssertEqual(OrientationCubePalette.axisLetters(on: behindCube(custom)),
                       OrientationCubePalette.brightAxisLetters)
    }

    func testBackgroundColorFollowsTheGradientDownTheScreen() {
        // The cube is near the top of a tall view, so its colour is close to
        // the gradient's top, darkened a little by the vignette.
        let c = OrientationCube.backgroundColor(
            top: SIMD3(repeating: 1), bottom: SIMD3(repeating: 0), viewSize: portrait)
        XCTAssertGreaterThan(c.x, 0.65)
        XCTAssertLessThan(c.x, 0.9)
    }
}
