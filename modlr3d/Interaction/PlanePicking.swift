//
//  PlanePicking.swift
//  modlr3d
//
//  Tappable plane tiles: the three origin plane pickers shown when a sketch
//  tool is waiting for a plane (spec §2.3), plus construction-plane quads.
//  Hit-testing mirrors HitTester's ray casting.
//

import Foundation
import simd

/// One tappable plane tile, drawn in the gizmo overlay pass.
nonisolated struct PlanePickerTile {
    /// Construction plane id; nil for the three world-plane tiles.
    var planeID: ConstructionPlaneID?
    var plane: SketchPlane
    /// Tile rectangle in plane-local coordinates.
    var localMin: SIMD2<Double>
    var localMax: SIMD2<Double>
    var color: SIMD4<Float>
    /// Origin tiles keep a constant on-screen size and sit in the quadrants
    /// nearest the viewer: `localMin`/`localMax` are then fractions of the outer
    /// edge, and the renderer (per frame) and the hit test (per tap) both
    /// resolve them with `resolved(gizmoUnit:side:)`.
    var screenProportional = false

    func scaled(by scale: Double) -> PlanePickerTile {
        var tile = self
        tile.localMin *= scale
        tile.localMax *= scale
        return tile
    }

    /// The tile turned to the quadrant of its plane on the side of `corner`
    /// (a world direction): each local axis runs the way `corner` does.
    func turned(toward corner: SIMD3<Double>) -> PlanePickerTile {
        var tile = self
        if simd_dot(plane.xAxis, corner) < 0 {
            (tile.localMin.x, tile.localMax.x) = (-localMax.x, -localMin.x)
        }
        if simd_dot(plane.yAxis, corner) < 0 {
            (tile.localMin.y, tile.localMax.y) = (-localMax.y, -localMin.y)
        }
        return tile
    }

    /// An origin tile as drawn and tapped: `gizmoUnit` is the camera's
    /// world-per-gizmo-unit at the origin, `side` the way toward its eye.
    func resolved(gizmoUnit: Double, side: SIMD3<Double>) -> PlanePickerTile {
        scaled(by: PlanePicking.originTileScale(gizmoUnit: gizmoUnit))
            .turned(toward: PlanePicking.nearCorner(side: side))
    }

    /// How far the tile reaches from its plane's origin along local x.
    var reach: Double { max(abs(localMin.x), abs(localMax.x)) }

    /// Quad corners in world space (CCW in plane space), for rendering.
    var worldCorners: [SIMD3<Float>] {
        [
            SIMD2(localMin.x, localMin.y),
            SIMD2(localMax.x, localMin.y),
            SIMD2(localMax.x, localMax.y),
            SIMD2(localMin.x, localMax.y),
        ].map { corner in
            let world = plane.toWorld(corner)
            return SIMD3(Float(world.x), Float(world.y), Float(world.z))
        }
    }
}

nonisolated enum PlanePicking {
    /// World tiles sit corner-to-origin so the three quads don't overlap.
    static let worldTileMin = 0.3
    static let worldTileMax = 2.3

    /// Outer edge of an origin tile as a fraction of the view's half height:
    /// 0.36, less a third of the tile's area (2026-12-26: they crowded the
    /// model).
    static let originTileViewFraction = 0.36 * 0.67.squareRoot()

    /// The same edge in gizmo units (`gizmoWorldScale(at:)`, the scale that
    /// keeps the gizmo the same size on screen), so the picker reads the
    /// same zoomed way out or in — on the iPad it was a speck when zoomed
    /// out and a wall when zoomed in (2026-09-14). Divided by
    /// `Renderer.gizmoViewFraction` (now 0.198): resizing the gizmo must
    /// change this with it, so the tiles keep their size.
    static let originTileGizmoUnits = originTileViewFraction / 0.198

    /// `color` with half its saturation: halfway to the gray of its own
    /// brightness, alpha kept.
    static func muted(_ color: SIMD4<Float>) -> SIMD4<Float> {
        let gray = 0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z
        let mixed = (color + SIMD4(repeating: gray)) / 2
        return SIMD4(mixed.x, mixed.y, mixed.z, color.w)
    }

    /// The three origin plane pickers (colors keyed like the gizmo axes by
    /// normal: +Y green, +Z blue, +X red, muted) as fractions of the outer edge —
    /// see `PlanePickerTile.screenProportional`. The inner corner gap keeps
    /// the three quads from overlapping. Not turned to a quadrant yet.
    static let originTiles: [PlanePickerTile] = {
        let lo = SIMD2(worldTileMin / worldTileMax, worldTileMin / worldTileMax)
        let hi = SIMD2(1.0, 1.0)
        return [
            PlanePickerTile(
                planeID: nil, plane: .ground, localMin: lo, localMax: hi,
                color: muted(SIMD4(0.35, 0.72, 0.28, 0.35)), screenProportional: true
            ),
            PlanePickerTile(
                planeID: nil, plane: .worldXY, localMin: lo, localMax: hi,
                color: muted(SIMD4(0.26, 0.47, 0.90, 0.35)), screenProportional: true
            ),
            PlanePickerTile(
                planeID: nil, plane: .worldYZ, localMin: lo, localMax: hi,
                color: muted(SIMD4(0.88, 0.26, 0.26, 0.35)), screenProportional: true
            ),
        ]
    }()

    /// The side the isometric view looks from.
    static let isometricSide = SIMD3<Double>(1, 1, 1)

    /// The origin tiles without a camera, as a unit test sees them: the
    /// 2.3 mm default, seen from the isometric view's side.
    static let worldTiles: [PlanePickerTile] = originTiles.map {
        $0.scaled(by: worldTileMax).turned(toward: nearCorner(side: isometricSide))
    }

    /// Picture a cube with one corner at the origin and one vertical edge
    /// toward the eye: this is the way from the origin to that edge. The
    /// ground tile is the cube's bottom face, so it lies in the quadrant
    /// nearest the eye, and the upright tiles are its two back faces,
    /// meeting at the vertical axis behind it. `side` is the way the view is
    /// seen from, not where the eye is, so only turning the view moves the
    /// tiles, never panning. One along an axis (Front, Top and so on) counts
    /// as the positive side, so rounding can't flip a tile.
    static func nearCorner(side: SIMD3<Double>) -> SIMD3<Double> {
        let slack = 1e-3 * simd_length(side)
        return SIMD3(side.x < -slack ? -1 : 1, 1, side.z < -slack ? -1 : 1)
    }

    /// World units of an origin tile's outer edge for a gizmo unit.
    static func originTileScale(gizmoUnit: Double) -> Double {
        max(gizmoUnit, 1e-9) * originTileGizmoUnits
    }

    /// Nearest tile hit by the ray, with its world-space distance.
    static func pick(
        ray: Ray, tiles: [PlanePickerTile]
    ) -> (tile: PlanePickerTile, distance: Float)? {
        var best: (tile: PlanePickerTile, distance: Float)?
        for tile in tiles {
            let plane = tile.plane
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
            guard local.x >= tile.localMin.x, local.x <= tile.localMax.x,
                  local.y >= tile.localMin.y, local.y <= tile.localMax.y
            else { continue }
            if best == nil || t < best!.distance {
                best = (tile, t)
            }
        }
        return best
    }
}
