//
//  ViewportBridge.swift
//  modlr3d
//
//  The contract between the editor (model side) and the Metal viewport
//  (render side). The viewport consumes ViewportScene and never mutates the
//  document; it reports events back through ViewportEventHandler.
//

import Foundation
import simd

/// Visualization-lite material (plan §B15): nil on a BodyDrawable keeps the
/// legacy shaded look exactly (metallic 0, legacy fixed highlight).
struct BodyMaterial: Equatable {
    var baseColor: SIMD4<Float>
    var metallic: Float = 0
    var roughness: Float = 0
    /// Glow, 0…1.
    var emission: Float = 0
    /// Encoded image bytes sampled as the albedo: through the mesh's
    /// texcoords, or projected (the `.image` pattern). Decoded into an
    /// MTLTexture keyed by (body id, textureRevision) — the image's
    /// fingerprint, so a new picture reloads and a rebuilt mesh does not.
    var textureData: Data? = nil
    var textureRevision: UInt64 = 0
    /// Texture mapping: `MaterialPattern.shaderValue`, one repeat (mm), turn (radians).
    var pattern: Float = 0
    var patternSize: Float = 10
    var patternRotation: Float = 0
}

extension BodyMaterial {
    /// The render-side form of a body's persisted appearance — the one
    /// mapping, shared by the body and by every live preview that stands in
    /// for it (push/pull, blend, shell, delete/replace face), which otherwise
    /// drew the default grey. The texture rides along only when the mesh can
    /// sample it: a rebuilt (boolean'd, blended, previewed) mesh has no
    /// texcoords, so it keeps the colour and drops the image — unless the
    /// image is projected (the `.image` pattern), which needs none.
    init(spec: BodyMaterialSpec, meshHasTexcoords: Bool) {
        let texture = meshHasTexcoords || spec.pattern == .image ? spec.baseColorTexture : nil
        self.init(
            baseColor: SIMD4<Float>(spec.baseColor),
            metallic: Float(spec.metallic),
            roughness: Float(spec.roughness),
            emission: Float(spec.emission),
            textureData: texture,
            textureRevision: texture.map(ImageFingerprint.of) ?? 0,
            pattern: spec.pattern.shaderValue,
            patternSize: Float(spec.patternSize),
            patternRotation: Float(spec.patternRotation * .pi / 180)
        )
    }
}

/// Everything the renderer needs to draw one body.
struct BodyDrawable: Identifiable {
    var id: BodyID
    var renderMesh: RenderMesh
    var edges: FeatureEdgeSet?
    /// Cache key: buffers are rebuilt only when (id, meshRevision) changes.
    var meshRevision: UInt64
    var modelMatrix: simd_float4x4
    var baseColor: SIMD4<Float>
    var selectionState: UInt32 = 0 // SelectionState raw value
    var isTranslucent: Bool = false
    /// A translucent "before" shape behind a live edit (the blend ghost):
    /// drawn faint and pushed back in depth, so it shows only where it
    /// sticks out of the preview (the corner a fillet removes), never
    /// flickering across the faces the two share.
    var isGhost: Bool = false
    /// False for a preview copy that must never read as a tap on its source
    /// (the Linear Pattern copies).
    var isPickable: Bool = true
    /// Optional appearance override; when set its baseColor/metallic/roughness
    /// replace `baseColor` and the default shading response.
    var material: BodyMaterial?
    /// The triangles drawn (indices into `renderMesh`) when the body leaves
    /// some out — faces wearing their own material, drawn as patches.
    /// Picking and section caps still use the whole `renderMesh`.
    var drawnIndices: [UInt32]?
    /// The GPU cache key for `drawnIndices`.
    var drawnRevision: UInt64?
    /// Draws this body's hidden edges faintly even when the scene-wide setting is off (the body Shell is hollowing).
    var showsHiddenEdges: Bool = false
    /// Draws this opaque body's occluded front faces and edges faintly over
    /// whatever covers it (Pattern – Linear's original behind overlapping copies).
    var showsThrough: Bool = false
    /// A ghost's fill colour instead of the plain ghost grey (the boolean
    /// tool's sets).
    var ghostTint: SIMD4<Float>?

    /// What the GPU buffers are cached on: the drawn triangles' revision.
    var gpuRevision: UInt64 { drawnRevision ?? meshRevision }

    /// Whether the faint reversed-depth edge pass draws this body: the
    /// scene-wide setting, or the body's own flag.
    func drawsHiddenEdges(sceneWide: Bool) -> Bool { sceneWide || showsHiddenEdges }

    /// Drawn in the blended pass: a tool preview, or a body whose material
    /// is see-through (glass, acrylic).
    var isSeeThrough: Bool { isTranslucent || (material?.baseColor.w ?? 1) < 0.999 }
}

/// Materials on single faces (spec §14): the triangles a body's drawable
/// leaves out, drawn in their own material in the body's coordinates —
/// opaque ones with the opaque bodies, see-through ones in the blended pass.
struct FacePatchDrawable {
    var bodyID: BodyID
    /// Changes whenever the triangles do: GPU buffers are cached on it.
    var key: String
    /// Three corners per triangle, with the body's (smooth) vertex normals.
    var positions: [SIMD3<Float>]
    var normals: [SIMD3<Float>]
    var modelMatrix: simd_float4x4
    var material: BodyMaterial
    var selectionState: UInt32
}

/// A decal (spec §14) as drawn: its image and its box in world space — the
/// body's triangles are drawn again, keeping what falls inside the box.
struct DecalDrawable: Identifiable {
    var id: UUID
    var bodyID: BodyID
    var image: Data
    var center: SIMD3<Float>
    /// Unit axes: along the width, up the height, out of the surface.
    var u: SIMD3<Float>
    var v: SIMD3<Float>
    var n: SIMD3<Float>
    var halfWidth: Float
    var halfHeight: Float
    /// How far in and out of the surface it reaches.
    var depth: Float
    var opacity: Float
    var isSelected: Bool
}

/// A snapshot of what the viewport should draw. Value type, rebuilt cheaply
/// by the editor on any model change (mesh arrays are CoW references).
/// A batch of world-space line segments drawn in one color (sketch entities,
/// pending rubber-band, profile highlights).
struct SketchLineBatch {
    /// Pairs: [a0,b0, a1,b1, ...]
    var segments: [SIMD3<Float>]
    var color: SIMD4<Float>
    /// A guide (the violet snap / inference lines): drawn at half the
    /// stroke width, and left out of the scene bounds (guides run far
    /// past the geometry).
    var isGuide = false
    /// Drawn over every body, not hidden behind them (the Loft tool's
    /// sections inside its preview).
    var onTop = false
}

/// A construction or temporary tool reference axis between its two drawn ends,
/// fainter where something is in front of it (`vertex_axisLine`). Permanent
/// construction axes fade out at both ends; temporary reference axes run
/// continuously across the viewport.
nonisolated struct AxisDrawable: Equatable {
    enum Style: Equatable {
        /// Permanent construction axis (`Create Axis`): world-anchored 3D dash-dot.
        case construction
        /// Temporary tool reference axis: thin continuous line extending across
        /// the viewport without end fade.
        case reference
    }

    var start: SIMD3<Float>
    var end: SIMD3<Float>
    var color: SIMD4<Float> = AxisDrawable.color
    var lineWidthScale: Float = 1
    var style: Style = .construction

    init(
        start: SIMD3<Float>,
        end: SIMD3<Float>,
        color: SIMD4<Float> = AxisDrawable.color,
        lineWidthScale: Float = 1,
        style: Style = .construction
    ) {
        self.start = start
        self.end = end
        self.color = color
        self.lineWidthScale = lineWidthScale
        self.style = style
    }

    static func reference(
        start: SIMD3<Float>,
        end: SIMD3<Float>,
        color: SIMD4<Float> = AxisDrawable.referenceColor,
        lineWidthScale: Float = 1
    ) -> AxisDrawable {
        AxisDrawable(start: start, end: end, color: color, lineWidthScale: lineWidthScale, style: .reference)
    }

    init(_ axis: ConstructionAxis) {
        let ends = axis.endpoints
        start = SIMD3<Float>(ends.start)
        end = SIMD3<Float>(ends.end)
    }

    /// Every permanent construction axis, being placed or finished: magenta,
    /// which nothing else in the view uses, so it never blends with a selected
    /// (blue) face, a snap face (violet) or either canvas.
    static let color = SIMD4<Float>(0.86, 0.12, 0.50, 1)
    /// Every temporary tool reference axis (Rotate Around Axis, Revolve,
    /// Circular Pattern, Plane Through Edge at Angle): soft violet (`#A357F5`),
    /// distinct from RGB world axes, blue selections, and magenta permanent axes.
    static let referenceColor = SIMD4<Float>(0.64, 0.34, 0.96, 1)
    /// What is left of it behind a surface or inside a solid.
    static let hiddenOpacity: Float = 0.6
}

/// Translucent triangles filling closed sketch profiles.
struct SketchFillBatch {
    /// Triangle list: 3 vertices per triangle, world space.
    var triangles: [SIMD3<Float>]
    var color: SIMD4<Float>
    /// Also drawn faintly where a body hides it (a picked face on the far
    /// side).
    var showsThrough = false
}

/// A point drawn as a dot of constant screen size, facing the viewer:
/// what is picked, what is being dragged, and where a pick can snap.
nonisolated struct PointMarker: Equatable {
    nonisolated enum Style: CaseIterable {
        /// A picked point: a white dot in a soft halo.
        case picked
        /// The point being dragged.
        case active
        /// Dragged to where it can't go.
        case invalid
        /// A point a pick or a drag snaps to.
        case hint
    }
    var position: SIMD3<Double>
    var style: Style = .picked
    /// Drawn over every body (a handle), not hidden behind them.
    var onTop = false
    /// Drawn faintly where a body hides it (snap dots inside or behind a solid).
    var showsThrough = false

    static let hiddenOpacity: Float = 0.6
}

/// Viewport display mode (spec §16.4). `.shaded` is the pre-mode renderer
/// exactly: lit fill + feature edges.
/// Display Modes ▸ Surface Analysis (spec §16.4): a false-colour overlay on
/// the shaded bodies — reflection stripes, or curvature as a colour ramp.
enum SurfaceAnalysis: String, CaseIterable, Equatable {
    case none, zebra, curvature

    var title: String {
        switch self {
        case .none: return L("None")
        case .zebra: return L("Zebra")
        case .curvature: return L("Curvature Map")
        }
    }

    /// The value the lit shaders read from `gridParams.w`.
    var shaderValue: Float {
        switch self {
        case .none: return 0
        case .zebra: return 1
        case .curvature: return 2
        }
    }
}

enum DisplayMode: String, CaseIterable, Equatable {
    /// Lit fill + feature edges (default).
    case shaded
    /// Lit fill only.
    case shadedNoEdges
    /// Feature edges over a depth-only prepass — hidden lines stay hidden,
    /// no fill.
    case wireframe
    /// Translucent fill (depth read, no write) + feature edges.
    case xray
}

/// Section view clip plane (spec §16.1). Fragments on the side the normal
/// points AWAY from — dot(p - point, normal) < 0 — are discarded in the lit,
/// edge, fill, and sketch-line shaders. Cut faces are left open (no caps).
struct SectionPlaneState: Equatable {
    var point: SIMD3<Float>
    var normal: SIMD3<Float>
    var enabled: Bool = true

    /// Shader-ready plane: xyz unit normal, w offset (dot(p, xyz) + w >= 0
    /// is kept). Zero when the normal is degenerate.
    var clipVector: SIMD4<Float> {
        let length = simd_length(normal)
        guard length > 1e-6 else { return .zero }
        let n = normal / length
        return SIMD4(n, -simd_dot(n, point))
    }
}

/// A reference image placed in the world (Insert Image, plan §B10). `origin`
/// is the quad CENTER; xAxis/yAxis are unit world directions spanning
/// width × height. Nonisolated so the texture cache can stay actor-free.
nonisolated struct ImageQuadDrawable: Identifiable, Sendable {
    let id: UUID
    var origin: SIMD3<Float>
    var xAxis: SIMD3<Float>
    var yAxis: SIMD3<Float>
    var width: Float
    var height: Float
    var opacity: Float = 1
    /// Encoded image bytes (PNG/JPEG). Decoded into an MTLTexture keyed by
    /// (id, textureRevision) — bump the revision to force a reload.
    var textureData: Data
    var textureRevision: UInt64 = 0
}

/// The extrude pull arrow ("the arrows are the interface for creating an
/// extrude"). Drawn in the overlay pass at the pull cap.
struct PullArrowState: Equatable {
    var origin: SIMD3<Float>
    var direction: SIMD3<Float> // unit
    /// Operation-validity feedback (spec §18): false renders the arrow red
    /// because committing the pending result would fail.
    var isValid: Bool = true
    /// Where the drag started from — the face or edge being modified. A
    /// faint dotted line runs from here along the axis to the handle.
    var base: SIMD3<Float>? = nil
    /// Where the handle sits along `direction`: +1 just past `origin`,
    /// its near tip touching it (beyond an extrude's cap); 0 centred on
    /// `origin` (a blend arrow, on the edge at size 0).
    var handleSide: Float = 1

    /// Gap between `origin` and the handle's near tip, gizmo units.
    static let handleGap: Float = 0.03

    /// The handle's centre: on the axis, just off `origin` on `handleSide`.
    /// Drawn and grabbed here; `unit` is world units per gizmo unit there.
    func handleCentre(unit: Float) -> SIMD3<Float> {
        origin + direction * (handleSide * (GizmoSlab.pullArrowLength / 2 + Self.handleGap) * unit)
    }
}

/// Which of Revolve's two handles: the ring's curved arrow (angle) or the
/// straight arrow on the axis (elevation).
enum RevolveHandle: Equatable {
    case angle
    case elevation
}

/// Revolve's handles: a ring about the axis through the profile's centroid,
/// the start radius, the end radius and the curved arrow at the current
/// angle, plus a straight arrow on the axis at the elevation. World space,
/// from the profile and axis (`RevolveGizmoOverlay` draws them; the viewport
/// grabs the curved arrow at `handlePoint`, the straight one at `liftPoint`).
/// The ring stays at the section's start height whatever the elevation.
struct RevolveHandleState: Equatable {
    /// The profile centroid projected onto the axis.
    var center: SIMD3<Double>
    /// Unit axis direction; a positive angle turns right-handed about it.
    var axis: SIMD3<Double>
    /// Unit direction from the centre to the profile centroid (angle 0).
    var radial: SIMD3<Double>
    /// The centroid's distance from the axis.
    var radius: Double
    /// Signed degrees.
    var angle: Double
    /// Signed mm along `axis` over the whole turn; 0 is flat.
    var elevation: Double = 0
    /// The handle last used (drawn in the accent colour).
    var activeHandle: RevolveHandle = .angle
    var isValid: Bool
    /// The picked axis, drawn as a line through the section's extent.
    var axisStart: SIMD3<Double>
    var axisEnd: SIMD3<Double>

    /// The ring point at `degrees` (right-handed about `axis`).
    func point(atDegrees degrees: Double) -> SIMD3<Double> {
        let a = degrees * .pi / 180
        return center + radius * (cos(a) * radial + sin(a) * simd_cross(axis, radial))
    }

    /// The unit tangent at `degrees`, pointing the way a positive angle turns.
    func tangent(atDegrees degrees: Double) -> SIMD3<Double> {
        let a = degrees * .pi / 180
        return -sin(a) * radial + cos(a) * simd_cross(axis, radial)
    }

    /// Where the curved arrow sits (and is grabbed).
    var handlePoint: SIMD3<Double> { point(atDegrees: angle) }

    /// Where the elevation arrow sits (and is grabbed): the ring centre
    /// raised by the elevation.
    var liftPoint: SIMD3<Double> { center + axis * elevation }

    var isFullTurn: Bool { abs(abs(angle) - 360) < 1e-9 }
}

struct ViewportScene {
    var bodies: [BodyDrawable] = []
    var decals: [DecalDrawable] = []
    var facePatches: [FacePatchDrawable] = []
    /// Active sketch grid; nil keeps the modeling view's ground grid.
    var gridPlane: SketchPlane?
    /// View ▸ Lock Grid Size: the minor spacing frozen at lock time; nil
    /// follows the zoom.
    var lockedGridSpacing: Double?
    /// Count the zoom-following grid in inches (an imperial display unit).
    var gridImperial = false
    /// Display Modes ▸ Surface Analysis.
    var surfaceAnalysis: SurfaceAnalysis = .none
    /// Move gizmo, when a body is selected. `scale` is finalized by the
    /// renderer each frame for constant screen size.
    var gizmo: GizmoState?
    /// Sketch overlay lines, drawn after the grid with edge depth bias.
    var sketchLines: [SketchLineBatch] = []
    /// Construction axes, with the one being placed.
    var axes: [AxisDrawable] = []
    /// Closed-profile fills, drawn between the grid and the sketch lines.
    var profileFills: [SketchFillBatch] = []
    /// Picked points and snap hints, drawn as dots.
    var pointMarkers: [PointMarker] = []
    /// Extrude pull arrow, drawn in the overlay pass.
    var pullArrow: PullArrowState?
    /// Plane picker tiles (origin planes + construction planes) shown while a
    /// sketch tool waits for a plane; drawn in the overlay pass.
    var planePickers: [PlanePickerTile] = []
    /// Camera side locked when origin plane pickers first appear, so they stay
    /// in that octant while the camera orbits until dismissed.
    var originPlaneSide: SIMD3<Double>? = nil
    /// Section view (spec §16.1); nil (or `enabled == false`) clips nothing.
    var sectionPlane: SectionPlaneState?
    /// Display mode (spec §16.4); `.shaded` matches the pre-mode output.
    var displayMode: DisplayMode = .shaded
    /// Extra low-alpha edge pass with a reversed depth test (spec §16.4
    /// "Show Hidden Edges").
    var showHiddenEdges: Bool = false
    /// Reference images, drawn after the grid and before profile fills.
    var imageQuads: [ImageQuadDrawable] = []
    /// Cheap planar blob shadows under body AABBs (visualization v1).
    var groundShadow: Bool = false
    /// The Visualization workspace (spec §14): its sun and colours light the
    /// scene, and the grid and edges are left out. Nil while modelling.
    var visualization: VisualizationLighting?
    /// Alpha of translucent tool previews (Tool Preview Opacity).
    var toolPreviewOpacity: Float = 0.55

    /// World-space AABB of everything drawn — bodies AND sketches — for
    /// fit-view. Nil when empty.
    ///
    /// Sketches count: a sketch on an empty document used to leave Zoom to
    /// Fit with nothing to frame, so it fell back to the DEFAULT camera — the
    /// drawing you were looking at head-on snapped to an isometric view with
    /// the 950 mm sketch off-screen (gotcha 38). The sketch overlay batches
    /// are already in world space, so folding them in costs one pass.
    var worldBounds: (min: SIMD3<Float>, max: SIMD3<Float>)? {
        var result: (min: SIMD3<Float>, max: SIMD3<Float>)?
        func fold(_ world: SIMD3<Float>) {
            if let current = result {
                result = (simd_min(current.min, world), simd_max(current.max, world))
            } else {
                result = (world, world)
            }
        }
        for body in bodies {
            let aabb = body.renderMesh.localAABB
            // Transform the 8 corners; cheap and correct for TRS.
            for i in 0..<8 {
                let corner = SIMD3<Float>(
                    (i & 1) == 0 ? aabb.min.x : aabb.max.x,
                    (i & 2) == 0 ? aabb.min.y : aabb.max.y,
                    (i & 4) == 0 ? aabb.min.z : aabb.max.z
                )
                let world4 = body.modelMatrix * SIMD4(corner, 1)
                fold(SIMD3(world4.x, world4.y, world4.z))
            }
        }
        for batch in sketchLines where !batch.isGuide {
            for point in batch.segments { fold(point) }
        }
        for batch in profileFills {
            for point in batch.triangles { fold(point) }
        }
        for axis in axes {
            fold(axis.start)
            fold(axis.end)
        }
        return result
    }
}
