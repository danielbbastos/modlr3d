//
//  OrientationCube.swift
//  modlr3d
//
//  Screen-corner orientation cube (spec §7.2): a small camera-tracking cube
//  drawn in the overlay pass. Tapping a face or corner snaps the turntable
//  camera to that orientation. Layout + hit math live in OrientationCube
//  (shared by rendering and tap routing); OrientationCubeRenderer draws it
//  as 26 flat-shaded rounded parts with thin outlines.
//

import Foundation
import Metal
import simd
import CoreGraphics

nonisolated enum OrientationCube {
    /// On-screen footprint (points) and placement in the top-trailing corner,
    /// below the navigation bar chrome.
    static let sizePoints: CGFloat = 104
    static let topInset: CGFloat = 112
    static let trailingInset: CGFloat = 34

    /// Cube-local half extent; the ortho volume leaves margin so the rotated
    /// cube (corner radius √3 ≈ 1.73) never clips its viewport.
    static let halfExtent: Float = 1
    static let orthoHalfExtent: Float = 1.75

    /// Radius of the fillet rounding every edge and corner, as a fraction
    /// of the half extent. A hit whose |coordinate| on a second axis is past
    /// `1 - bevel` lies on that axis's edge bevel; on all three, a corner.
    static let bevel: Float = 0.3
    /// Hits with all three |coordinates| above this fraction of the half
    /// extent count as corner taps (two of them: an edge).
    static let cornerFraction: Float = 1 - bevel

    /// The axis tripod: three positive axes from just outside the cube's
    /// (−X, −Y, −Z) corner, X red, Y green, Z blue, like the grid's axes.
    static let tripodGap: Float = 0.14
    static let tripodLength: Float = 2 * halfExtent + 2 * tripodGap + 0.45
    static var tripodOrigin: SIMD3<Float> { SIMD3(repeating: -(halfExtent + tripodGap)) }
    static let tripodAxes: [(name: String, direction: SIMD3<Float>)] = [
        ("X", SIMD3(1, 0, 0)), ("Y", SIMD3(0, 1, 0)), ("Z", SIMD3(0, 0, 1)),
    ]

    /// The cube's left edge in a full-bleed view `viewWidth` wide.
    static func minX(viewWidth: CGFloat) -> CGFloat { viewWidth - trailingInset - sizePoints }

    static func rect(in viewSize: CGSize) -> CGRect {
        CGRect(
            x: minX(viewWidth: viewSize.width),
            y: topInset,
            width: sizePoints,
            height: sizePoints
        )
    }

    /// The background gradient's colour behind the cube's centre. Mirrors
    /// fragment_backgroundGradient, vignette included.
    static func backgroundColor(
        top: SIMD3<Float>, bottom: SIMD3<Float>, viewSize: CGSize
    ) -> SIMD3<Float> {
        guard viewSize.width > 0, viewSize.height > 0 else { return top }
        let cube = rect(in: viewSize)
        let u = Float(cube.midX / viewSize.width)
        let v = min(max(Float(1 - cube.midY / viewSize.height), 0), 1)
        let color: SIMD3<Float> = bottom + (top - bottom) * v
        let centered = SIMD2<Float>(u - 0.5, v - 0.45)
        let vignette: Float = 1 - 0.18 * simd_dot(centered, centered) * 2.2
        return color * vignette
    }

    // MARK: - Face labels (spec §7.2)

    /// A standard-view name drawn over the cube face that snaps to it.
    nonisolated struct FaceLabel: Identifiable, Equatable, Sendable {
        var id: String { name }
        /// Matches `StandardView.rawValue`, so the cube and the Views menu
        /// never disagree about which way is Front.
        var name: String
        /// The name as shown, in the person's language.
        var title: String { LKey(name) }
        var point: CGPoint
        /// Fades as the face turns away, so only the faces you could actually
        /// tap are named and the cube does not turn into a wall of text.
        var opacity: Double
        /// Linear map (tx = ty = 0) from label points (x right, y down, at
        /// natural size head-on) to screen points, so a face name is drawn as
        /// if printed on its face. Identity for the tripod letters.
        var transform: CGAffineTransform = .identity
    }

    /// Outward normal of each named face, and the up direction of its name
    /// within the face (text right = cross(up, normal)). Derived from
    /// `StandardView`: azimuth 0 / elevation 0 puts the eye on -Y, which is
    /// Front. Top and Bottom read upright from the Front side.
    static let faceNormals: [(name: String, normal: SIMD3<Float>, up: SIMD3<Float>)] = [
        (StandardView.front.rawValue, SIMD3(0, -1, 0), SIMD3(0, 0, 1)),
        (StandardView.back.rawValue, SIMD3(0, 1, 0), SIMD3(0, 0, 1)),
        (StandardView.right.rawValue, SIMD3(1, 0, 0), SIMD3(0, 0, 1)),
        (StandardView.left.rawValue, SIMD3(-1, 0, 0), SIMD3(0, 0, 1)),
        (StandardView.top.rawValue, SIMD3(0, 0, 1), SIMD3(0, 1, 0)),
        (StandardView.bottom.rawValue, SIMD3(0, 0, -1), SIMD3(0, -1, 0)),
    ]

    /// A face must be turned at least this far toward the camera to be named.
    /// Names are foreshortened with their face, like ink printed on it, so
    /// they stay fully opaque across most of the range and only fade where the
    /// face is so edge-on that its squashed name would be an unreadable smear:
    /// a smoothstep that ends just under the 0.43 facing of the default
    /// isometric's Top.
    static let labelMinFacing: Float = 0.2
    static let labelFullFacing: Float = 0.42

    /// The width of a face name's frame, in points: the flat square's width
    /// on screen when seen head-on, with a 10% margin.
    static var faceLabelWidth: CGFloat {
        let flat = CGFloat(2 * halfExtent * (1 - bevel))
        let pointsPerUnit: CGFloat = sizePoints / 2 / CGFloat(orthoHalfExtent)
        return flat * pointsPerUnit * 0.9
    }

    /// The linear map that draws a face name as if printed on its face: label
    /// x (right) follows cross(up, normal), label y (down) follows -up, both
    /// projected orthographically onto the screen. When the name's up would
    /// point down the screen it is turned 180° within the face instead, so it
    /// never reads upside down; it is never mirrored.
    static func labelTransform(
        up: SIMD3<Float>, normal: SIMD3<Float>, camera: TurntableCamera
    ) -> CGAffineTransform {
        let view = camera.viewMatrix
        let camRight = SIMD3(view.columns.0.x, view.columns.1.x, view.columns.2.x)
        let camUp = SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y)
        let right: SIMD3<Float> = simd_cross(up, normal)
        var a: Float = simd_dot(right, camRight)
        var b: Float = -simd_dot(right, camUp)
        var c: Float = -simd_dot(up, camRight)
        var d: Float = simd_dot(up, camUp)
        if d < -1e-4 {
            a = -a; b = -b; c = -c; d = -d
        }
        return CGAffineTransform(a: CGFloat(a), b: CGFloat(b), c: CGFloat(c),
                                 d: CGFloat(d), tx: 0, ty: 0)
    }

    /// Named faces currently turned toward the camera, in screen points.
    ///
    /// Pure layout: the same projection the cube is drawn with, so a label
    /// always sits on the face it names, at any orientation.
    static func faceLabels(camera: TurntableCamera, viewSize: CGSize) -> [FaceLabel] {
        guard viewSize.width > 0, viewSize.height > 0 else { return [] }
        let eyeOffset = camera.position - camera.target
        guard simd_length(eyeOffset) > 1e-6 else { return [] }
        let eye = simd_normalize(eyeOffset)
        let vp = viewProjection(camera: camera, viewSize: viewSize)

        return faceNormals.compactMap { face in
            let facing = simd_dot(face.normal, eye)
            guard facing > labelMinFacing else { return nil }
            // On the surface: the name is printed on the face.
            let centre = face.normal * halfExtent
            let clip = vp * SIMD4(centre.x, centre.y, centre.z, 1)
            guard abs(clip.w) > 1e-6 else { return nil }
            let ndc = SIMD3(clip.x, clip.y, clip.z) / clip.w
            let point = CGPoint(
                x: CGFloat(ndc.x * 0.5 + 0.5) * viewSize.width,
                y: CGFloat(1 - (ndc.y * 0.5 + 0.5)) * viewSize.height
            )
            // Smoothstep from invisible at labelMinFacing to opaque at
            // labelFullFacing.
            let span: Float = labelFullFacing - labelMinFacing
            let t: Float = min(max((facing - labelMinFacing) / span, 0), 1)
            let fade: Float = t * t * (3 - 2 * t)
            return FaceLabel(name: face.name, point: point, opacity: Double(fade),
                             transform: labelTransform(up: face.up, normal: face.normal,
                                                       camera: camera))
        }
    }

    /// Where each tripod axis ends, in screen points, for its letter.
    static func axisLabels(camera: TurntableCamera, viewSize: CGSize) -> [FaceLabel] {
        guard viewSize.width > 0, viewSize.height > 0 else { return [] }
        let vp = viewProjection(camera: camera, viewSize: viewSize)
        return tripodAxes.compactMap { axis in
            let tip = tripodOrigin + axis.direction * (tripodLength + 0.22)
            let clip = vp * SIMD4(tip.x, tip.y, tip.z, 1)
            guard abs(clip.w) > 1e-6 else { return nil }
            let ndc = SIMD3(clip.x, clip.y, clip.z) / clip.w
            // An axis pointing straight at the eye has no length on screen;
            // its letter would sit on the origin, so fade it.
            let eye = simd_normalize(camera.position - camera.target)
            let foreshortened = 1 - abs(simd_dot(axis.direction, eye))
            return FaceLabel(
                name: axis.name,
                point: CGPoint(x: CGFloat(ndc.x * 0.5 + 0.5) * viewSize.width,
                               y: CGFloat(1 - (ndc.y * 0.5 + 0.5)) * viewSize.height),
                opacity: Double(min(1, max(0, foreshortened * 4))))
        }
    }

    /// Rotation-only view of the camera (world → view, no translation).
    static func rotationView(of camera: TurntableCamera) -> simd_float4x4 {
        var view = camera.viewMatrix
        view.columns.3 = SIMD4(0, 0, 0, 1)
        return view
    }

    /// Full view-projection for the cube: camera rotation → small ortho
    /// volume → NDC placement in the corner viewport.
    static func viewProjection(camera: TurntableCamera, viewSize: CGSize) -> simd_float4x4 {
        let ortho = Matrices.orthographic(
            halfWidth: orthoHalfExtent,
            halfHeight: orthoHalfExtent,
            // Deeper than wide: the axis tripod reaches past the cube's
            // corners, and must not be clipped as the cube turns.
            near: -3,
            far: 3
        )
        let r = rect(in: viewSize)
        var placement = matrix_identity_float4x4
        placement.columns.0.x = Float(r.width / viewSize.width)
        placement.columns.1.y = Float(r.height / viewSize.height)
        placement.columns.3.x = Float(2 * r.midX / viewSize.width - 1)
        placement.columns.3.y = Float(1 - 2 * r.midY / viewSize.height)
        return placement * ortho * rotationView(of: camera)
    }

    /// Face/corner under a tap, as the camera pose looking at it head-on;
    /// nil when the tap misses the cube. A dedicated mini ray is built in
    /// cube-local space: an ortho ray through the tap's corner-viewport
    /// coordinates, un-rotated by the camera basis.
    ///
    /// `facesOnly` (a fingertip): always the nearest face, never an edge or a
    /// corner — the bevels are ignored under a finger, which is too
    /// coarse to aim at them; the Pencil and a pointer pick them (an edge is a
    /// 45° view between its two faces, a corner an isometric one).
    static func hitPose(
        at point: CGPoint, camera: TurntableCamera, viewSize: CGSize,
        facesOnly: Bool = false
    ) -> TurntableCamera? {
        let r = rect(in: viewSize)
        guard r.width > 0, r.contains(point) else { return nil }
        let u = Float((point.x - r.midX) / (r.width / 2))
        let v = Float(-(point.y - r.midY) / (r.height / 2))

        // Camera basis in world space (view matrix rows).
        let view = camera.viewMatrix
        let right = SIMD3(view.columns.0.x, view.columns.1.x, view.columns.2.x)
        let up = SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y)
        let back = SIMD3(view.columns.0.z, view.columns.1.z, view.columns.2.z)

        let origin = right * (u * orthoHalfExtent)
            + up * (v * orthoHalfExtent)
            + back * (orthoHalfExtent * 2)
        let direction = -back
        guard let hit = intersectCube(origin: origin, direction: direction) else { return nil }

        let p = hit / halfExtent
        let normal: SIMD3<Float>
        let onBevel = SIMD3<Float>(
            abs(p.x) > cornerFraction ? (p.x < 0 ? -1 : 1) : 0,
            abs(p.y) > cornerFraction ? (p.y < 0 ? -1 : 1) : 0,
            abs(p.z) > cornerFraction ? (p.z < 0 ? -1 : 1) : 0)
        let bevelAxes = (onBevel.x != 0 ? 1 : 0) + (onBevel.y != 0 ? 1 : 0) + (onBevel.z != 0 ? 1 : 0)
        if !facesOnly, bevelAxes >= 2 {
            // An edge (two axes) or a corner (three): look down the bisector.
            normal = simd_normalize(onBevel)
        } else {
            // Face: the axis with the dominant coordinate.
            let a = abs(p)
            if a.x >= a.y && a.x >= a.z {
                normal = SIMD3(p.x < 0 ? -1 : 1, 0, 0)
            } else if a.y >= a.z {
                normal = SIMD3(0, p.y < 0 ? -1 : 1, 0)
            } else {
                normal = SIMD3(0, 0, p.z < 0 ? -1 : 1)
            }
        }
        return pose(lookingAlong: normal, from: camera)
    }

    /// Turntable pose with the eye along `normal` (unit, world space).
    /// Top/bottom look straight down / up (±elevationLimit = ±90°) and keep
    /// the current azimuth.
    static func pose(
        lookingAlong normal: SIMD3<Float>, from camera: TurntableCamera
    ) -> TurntableCamera {
        var cam = camera
        cam.roll = 0
        cam.elevation = min(
            max(asin(min(max(normal.z, -1), 1)), -TurntableCamera.elevationLimit),
            TurntableCamera.elevationLimit
        )
        if abs(normal.x) + abs(normal.y) > 1e-5 {
            cam.azimuth = atan2(normal.x, -normal.y)
        }
        return cam
    }

    /// Slab intersection with the cube [-halfExtent, halfExtent]³; returns
    /// the entry point (or the origin when starting inside).
    static func intersectCube(
        origin: SIMD3<Float>, direction: SIMD3<Float>
    ) -> SIMD3<Float>? {
        var tMin = -Float.infinity
        var tMax = Float.infinity
        for i in 0..<3 {
            let o = origin[i]
            let d = direction[i]
            if abs(d) < 1e-8 {
                if abs(o) > halfExtent { return nil }
                continue
            }
            var t0 = (-halfExtent - o) / d
            var t1 = (halfExtent - o) / d
            if t0 > t1 { swap(&t0, &t1) }
            tMin = max(tMin, t0)
            tMax = min(tMax, t1)
        }
        guard tMin <= tMax, tMax > 0 else { return nil }
        return origin + direction * max(tMin, 0)
    }
}

/// The orientation cube's colours for one canvas appearance: the cube body,
/// its rounded edges, and the ink of the labels drawn over it. Pure values,
/// so tests can check contrast.
nonisolated struct OrientationCubePalette: Equatable, Sendable {
    var face: SIMD3<Float>
    var bevel: SIMD3<Float>
    var ambient: Float
    var diffuse: Float
    /// Face-name text colour.
    var labelInk: SIMD3<Float>

    /// Outline colour drawn around each flat face and each spherical corner.
    var outline: SIMD4<Float>

    /// A part's lit colour: the face colour on a flat face, the bevel colour
    /// on an edge fillet or a corner, times (ambient + diffuse * lambert),
    /// clamped.
    func shade(_ kind: OrientationCubeRenderer.Facet.Kind, lambert: Float) -> SIMD4<Float> {
        let base = kind == .face ? face : bevel
        let c = simd_min(base * (ambient + diffuse * lambert), SIMD3(repeating: 1))
        return SIMD4(c, 1)
    }

    /// The light canvas is a mid grey (about 0.8), so the light cube's faces
    /// stay brighter than it at any angle and its bevels frame them darker.
    static func palette(dark: Bool) -> Self {
        dark
            ? Self(face: SIMD3(0.24, 0.245, 0.255), bevel: SIMD3(0.33, 0.335, 0.345),
                   ambient: 0.72, diffuse: 0.45,
                   labelInk: SIMD3(repeating: 1),
                   outline: SIMD4(0.10, 0.105, 0.11, 1))
            : Self(face: SIMD3(0.915, 0.92, 0.935), bevel: SIMD3(0.74, 0.76, 0.80),
                   ambient: 0.90, diffuse: 0.10,
                   labelInk: SIMD3(0.16, 0.17, 0.20),
                   outline: SIMD4(0.47, 0.50, 0.55, 1))
    }

    /// Tripod letter colours, X / Y / Z: bright for a dark background, deep
    /// for a light one.
    static let brightAxisLetters: [SIMD3<Float>] = [
        SIMD3(0.92, 0.36, 0.36), SIMD3(0.36, 0.78, 0.40), SIMD3(0.35, 0.55, 0.98),
    ]
    static let deepAxisLetters: [SIMD3<Float>] = [
        SIMD3(0.68, 0.12, 0.12), SIMD3(0.08, 0.40, 0.15), SIMD3(0.12, 0.30, 0.78),
    ]

    /// The letter set that reads better on `background`, judged by its least
    /// readable letter. The letters sit on the background itself, which
    /// Visualize sets apart from the app's appearance, so light or dark mode
    /// alone cannot choose them.
    static func axisLetters(on background: SIMD3<Float>) -> [SIMD3<Float>] {
        func worst(_ letters: [SIMD3<Float>]) -> Float {
            letters.map { contrast($0, background) }.min() ?? 0
        }
        return worst(brightAxisLetters) > worst(deepAxisLetters) ? brightAxisLetters : deepAxisLetters
    }

    /// WCAG contrast ratio of two sRGB colours, 1...21.
    static func contrast(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private static func luminance(_ c: SIMD3<Float>) -> Float {
        func linear(_ v: Float) -> Float {
            v <= 0.03928 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.x) + 0.7152 * linear(c.y) + 0.0722 * linear(c.z)
    }
}


/// Draws the orientation cube in the overlay pass: a cube with filleted
/// edges and spherical corners, split into 26 parts (6 faces, 12 edge
/// fillets, 8 corners — each a tap target). Every part is shaded in one flat
/// colour against a light fixed to the camera, so the boundaries stay crisp;
/// thin outlines trace the flat faces and the corner patches; then the X/Y/Z
/// tripod in the axis colours. Light or dark with the canvas.
final class OrientationCubeRenderer {
    nonisolated struct Facet: Sendable {
        nonisolated enum Kind: Sendable, Equatable { case face, edge, corner }
        var vertexRange: Range<Int>
        var normal: SIMD3<Float>
        var kind: Kind
    }

    private var facets: [Facet] = []
    private var vertexBuffer: MTLBuffer?
    private var edgeBuffer: MTLBuffer?
    private var edgeVertexCount = 0
    private var tripodBuffer: MTLBuffer?

    static let axisColors: [SIMD4<Float>] = [
        SIMD4(0.85, 0.30, 0.30, 1), SIMD4(0.30, 0.70, 0.35, 1), SIMD4(0.25, 0.45, 0.90, 1),
    ]

    /// Grid coordinates along one in-plane axis of a cube face:
    /// -(inner + r tan t), t 45° → 0, then +(inner + r tan t), t 0 → 45°.
    /// Cells 0..<n are the negative fillet span, cell n the flat middle,
    /// cells n+1... the positive fillet span.
    nonisolated private static func gridCoords(segments n: Int, inner: Float, r: Float) -> [Float] {
        var coords: [Float] = []
        for k in 0...n {
            let t = Float.pi / 4 * Float(n - k) / Float(n)
            coords.append(-(inner + r * tan(t)))
        }
        for k in 0...n {
            let t = Float.pi / 4 * Float(k) / Float(n)
            coords.append(inner + r * tan(t))
        }
        return coords
    }

    /// The rounded cube as 26 triangle lists, one per part, each wound
    /// counter-clockwise seen from outside. Each cube face is a grid whose
    /// flat middle span runs between ±inner and whose outer rows wrap round
    /// the fillet of radius r = halfExtent * bevel; a grid point p is pushed
    /// onto the surface as c + r * normalize(p - c), c = clamp(p, -inner, inner).
    /// A cell's part is keyed by its sign vector (the face's axis sign plus
    /// the sign of each outer span it lies in), so the two halves of a
    /// fillet, built from neighbouring faces, land in one part; the part's
    /// normal is that sign vector normalised. Faces, then edges, then
    /// corners, each in first-built order. Pure, so tests can check it.
    nonisolated static func roundedFacets(
        segments: Int = 6
    ) -> [(triangles: [SIMD3<Float>], normal: SIMD3<Float>, kind: Facet.Kind)] {
        let h = OrientationCube.halfExtent
        let inner = h * (1 - OrientationCube.bevel)
        let r = h - inner
        let n = max(1, segments)
        let coords = gridCoords(segments: n, inner: inner, r: r)

        func surface(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let c = simd_clamp(p, SIMD3(repeating: -inner), SIMD3(repeating: inner))
            let d = p - c
            let len = simd_length(d)
            return len > 1e-7 ? c + r * (d / len) : c
        }
        func spanSign(_ cell: Int) -> Int32 { cell < n ? -1 : (cell > n ? 1 : 0) }

        var order: [SIMD3<Int32>] = []
        var parts: [SIMD3<Int32>: [SIMD3<Float>]] = [:]
        for axis in 0..<3 {
            let b = (axis + 1) % 3, c = (axis + 2) % 3
            for sign: Float in [-1, 1] {
                func vertex(_ i: Int, _ j: Int) -> SIMD3<Float> {
                    var p = SIMD3<Float>.zero
                    p[axis] = sign * h
                    p[b] = coords[i]
                    p[c] = coords[j]
                    return surface(p)
                }
                for i in 0..<(coords.count - 1) {
                    for j in 0..<(coords.count - 1) {
                        var key = SIMD3<Int32>.zero
                        key[axis] = sign > 0 ? 1 : -1
                        key[b] = spanSign(i)
                        key[c] = spanSign(j)
                        let v00 = vertex(i, j), v10 = vertex(i + 1, j)
                        let v11 = vertex(i + 1, j + 1), v01 = vertex(i, j + 1)
                        // e_b × e_c = e_axis: (00, 10, 11) is CCW seen from +axis.
                        let tris = sign > 0
                            ? [v00, v10, v11, v00, v11, v01]
                            : [v00, v11, v10, v00, v01, v11]
                        if parts[key] == nil { order.append(key) }
                        parts[key, default: []].append(contentsOf: tris)
                    }
                }
            }
        }

        func kind(_ key: SIMD3<Int32>) -> Facet.Kind {
            switch (key.x != 0 ? 1 : 0) + (key.y != 0 ? 1 : 0) + (key.z != 0 ? 1 : 0) {
            case 1: return .face
            case 2: return .edge
            default: return .corner
            }
        }
        let rank: [Facet.Kind: Int] = [.face: 0, .edge: 1, .corner: 2]
        let sorted = order.enumerated().sorted { lhs, rhs in
            let a = rank[kind(lhs.element)]!, b = rank[kind(rhs.element)]!
            return a != b ? a < b : lhs.offset < rhs.offset
        }
        return sorted.map { entry in
            let key = entry.element
            return (parts[key]!, simd_normalize(SIMD3<Float>(key)), kind(key))
        }
    }

    /// The outlines as a line list: the four sides of each face's flat square
    /// (at ±halfExtent, corners at ±inner), and for each corner the three
    /// quarter-circle arcs bounding its spherical patch, centred on the
    /// corner's (±inner, ±inner, ±inner) with radius r, each running between
    /// two axis directions. Arcs are sampled at the mesh grid's angles (0 to
    /// 45° in `segments` steps, mirrored to 90°), so they lie on mesh vertices.
    nonisolated static func outlineSegments(segments: Int = 6) -> [SIMD3<Float>] {
        let h = OrientationCube.halfExtent
        let inner = h * (1 - OrientationCube.bevel)
        let r = h - inner
        let n = max(1, segments)
        var lines: [SIMD3<Float>] = []

        for axis in 0..<3 {
            let b = (axis + 1) % 3, c = (axis + 2) % 3
            for sign: Float in [-1, 1] {
                var square: [SIMD3<Float>] = []
                for (u, v): (Float, Float) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] {
                    var p = SIMD3<Float>.zero
                    p[axis] = sign * h
                    p[b] = u * inner
                    p[c] = v * inner
                    square.append(p)
                }
                for k in 0..<4 { lines.append(contentsOf: [square[k], square[(k + 1) % 4]]) }
            }
        }

        // Angles from the first axis: 0 → 45° as on one face's grid, then
        // mirrored (90° - t) as on the neighbouring face's grid.
        let step = Float.pi / 4 / Float(n)
        var angles: [Float] = []
        for k in 0...n { angles.append(step * Float(k)) }
        for k in (0..<n).reversed() { angles.append(Float.pi / 2 - step * Float(k)) }
        for sx: Float in [-1, 1] {
            for sy: Float in [-1, 1] {
                for sz: Float in [-1, 1] {
                    let signs = SIMD3(sx, sy, sz)
                    let centre = signs * inner
                    for (a, b) in [(0, 1), (1, 2), (2, 0)] {
                        var ea = SIMD3<Float>.zero, eb = SIMD3<Float>.zero
                        ea[a] = signs[a]
                        eb[b] = signs[b]
                        let points = angles.map { angle -> SIMD3<Float> in
                            let direction: SIMD3<Float> = ea * cos(angle) + eb * sin(angle)
                            return centre + direction * r
                        }
                        for k in 0..<(points.count - 1) {
                            lines.append(contentsOf: [points[k], points[k + 1]])
                        }
                    }
                }
            }
        }
        return lines
    }

    func prepare(device: MTLDevice) {
        guard vertexBuffer == nil else { return }
        var vertices: [SIMD3<Float>] = []
        var built: [Facet] = []
        for part in Self.roundedFacets() {
            let start = vertices.count
            vertices.append(contentsOf: part.triangles)
            built.append(Facet(vertexRange: start..<vertices.count, normal: part.normal, kind: part.kind))
        }
        facets = built
        vertexBuffer = Self.buffer(device, vertices)
        // Outline just proud of the surface so it wins the depth test.
        let lines = Self.outlineSegments().map { $0 * 1.004 }
        edgeVertexCount = lines.count
        edgeBuffer = Self.buffer(device, lines)
        let o = OrientationCube.tripodOrigin
        var tripod: [SIMD3<Float>] = []
        for axis in OrientationCube.tripodAxes {
            tripod.append(contentsOf: [o, o + axis.direction * OrientationCube.tripodLength])
        }
        tripodBuffer = Self.buffer(device, tripod)
    }

    private static func buffer(_ device: MTLDevice, _ points: [SIMD3<Float>]) -> MTLBuffer? {
        points.withUnsafeBytes { raw in
            device.makeBuffer(bytes: raw.baseAddress!,
                              length: points.count * MemoryLayout<SIMD3<Float>>.stride,
                              options: .storageModeShared)
        }
    }

    private func setColor(_ color: SIMD4<Float>, encoder: MTLRenderCommandEncoder) {
        var body = BodyUniforms()
        body.modelMatrix = matrix_identity_float4x4
        body.baseColor = color
        encoder.setVertexBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                               index: Int(BufferIndexBodyUniforms.rawValue))
        encoder.setFragmentBytes(&body, length: MemoryLayout<BodyUniforms>.stride,
                                 index: Int(BufferIndexBodyUniforms.rawValue))
    }

    func draw(
        encoder: MTLRenderCommandEncoder,
        pipelines: PipelineStore,
        camera: TurntableCamera,
        viewSize: CGSize,
        dark: Bool
    ) {
        let palette = OrientationCubePalette.palette(dark: dark)
        guard let vertexBuffer, let edgeBuffer, let tripodBuffer,
              viewSize.width > 0, viewSize.height > 0
        else { return }

        var frame = FrameUniforms()
        frame.viewProjectionMatrix = OrientationCube.viewProjection(
            camera: camera, viewSize: viewSize
        )

        encoder.setRenderPipelineState(pipelines.unlitColor)
        encoder.setDepthStencilState(pipelines.depthReadWrite)
        encoder.setVertexBytes(&frame, length: MemoryLayout<FrameUniforms>.stride,
                               index: Int(BufferIndexFrameUniforms.rawValue))
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: Int(BufferIndexPositions.rawValue))

        // A key light fixed to the camera (up-left, toward the viewer), so
        // whichever parts face the user stay lit as the cube turns.
        let view = OrientationCube.rotationView(of: camera)
        let light = simd_normalize(SIMD3<Float>(-0.35, 0.55, 1))
        for facet in facets {
            let n4 = view * SIMD4(facet.normal, 0)
            let lambert = max(0, simd_dot(SIMD3(n4.x, n4.y, n4.z), light))
            setColor(palette.shade(facet.kind, lambert: lambert), encoder: encoder)
            encoder.drawPrimitives(
                type: .triangle,
                vertexStart: facet.vertexRange.lowerBound,
                vertexCount: facet.vertexRange.count
            )
        }

        setColor(palette.outline, encoder: encoder)
        encoder.setVertexBuffer(edgeBuffer, offset: 0, index: Int(BufferIndexPositions.rawValue))
        encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: edgeVertexCount)

        encoder.setVertexBuffer(tripodBuffer, offset: 0, index: Int(BufferIndexPositions.rawValue))
        for (index, color) in Self.axisColors.enumerated() {
            setColor(color, encoder: encoder)
            encoder.drawPrimitives(type: .line, vertexStart: index * 2, vertexCount: 2)
        }
    }
}
