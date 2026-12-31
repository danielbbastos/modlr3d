//
//  OCCTBridge.h
//  modlr3d — OCCT B-rep port, Milestone 0 (spike)
//
//  Narrow Obj-C facade over OpenCASCADE. Swift links ONLY against this header,
//  never OCCT's C++ headers — keeping the template-heavy kernel behind a stable
//  C/Obj-C surface (see docs/OCCT_BREP_PORT_DESIGN.md). This M0 surface exists
//  only to prove the toolchain: mesh a box, and confirm an extruded circle
//  becomes ONE analytic cylindrical face (the fix for the 48-gon-prism bug).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Result of tessellating a B-rep solid into a triangle mesh.
@interface OCCTMeshResult : NSObject
@property (nonatomic, readonly) NSInteger triangleCount;
@property (nonatomic, readonly) NSInteger vertexCount;
/// Exact solid volume from `BRepGProp` (mm³), independent of tessellation.
@property (nonatomic, readonly) double volume;
@end

/// Count of faces by analytic surface type on a solid.
@interface OCCTFaceTypeCounts : NSObject
@property (nonatomic, readonly) NSInteger planar;
@property (nonatomic, readonly) NSInteger cylindrical;
@property (nonatomic, readonly) NSInteger other;
@end

/// Per-face slice inside `OCCTRenderMesh`, allowing `GPUResourceCache` to
/// reuse unchanged faces' vertex/normal slots in existing Metal buffers.
typedef struct {
    uint32_t faceIndex;
    uint32_t vertexOffset;
    uint32_t vertexCount;
    uint32_t indexOffset;
    uint32_t indexCount;
    uint32_t _pad;
    uint64_t contentKey;
} OCCTFaceMeshRange;

/// A tessellated triangle mesh with SMOOTH per-vertex normals evaluated from the
/// analytic surface (not per-facet). Buffers are tightly packed:
///   positions/normals: `vertexCount` × 3 floats (x,y,z), plane-local
///   indices:           `triangleCount` × 3 uint32
@interface OCCTRenderMesh : NSObject
@property (nonatomic, readonly) NSInteger vertexCount;
@property (nonatomic, readonly) NSInteger triangleCount;
@property (nonatomic, readonly) NSData *positions;  // float32 x 3 x vertexCount
@property (nonatomic, readonly) NSData *normals;    // float32 x 3 x vertexCount
@property (nonatomic, readonly) NSData *indices;    // uint32  x 3 x triangleCount
/// One uint32 PER TRIANGLE: the 1-based index of the OCCT face that triangle
/// tessellates, into `TopExp::MapShapes(shape, TopAbs_FACE)` — the same
/// numbering the health report's "Face3" uses. 0 = unknown. This is the
/// bridge between mesh-derived face groups and kernel-history element naming
/// (docs/TOPO_NAMING_HISTORY_DESIGN.md step 1): a mesh face claims an OCCT
/// face by majority vote over its triangles' entries here.
@property (nonatomic, readonly) NSData *faceIndices;
/// Packed `OCCTFaceMeshRange` array, one entry per tessellated face.
@property (nonatomic, readonly) NSData *faceRanges;
@end

/// The B-rep's edges as line-list segments on the face triangulation, paired
/// with each segment's 1-based `TopExp::MapShapes(shape, TopAbs_EDGE)` index.
@interface OCCTEdgeSegments : NSObject
@property (nonatomic, readonly) NSData *segments;     // float32 x 6 x segmentCount
@property (nonatomic, readonly) NSData *edgeIndices;  // uint32 x segmentCount (1-based edgeMap index)
@property (nonatomic, readonly) NSInteger segmentCount;
@end

/// What a STEP file says about one imported shape (#133).
@interface OCCTImportedPart : NSObject
/// The product or solid name; empty when the file gives none.
@property (nonatomic, readonly) NSString *name;
/// Red, green, blue and opacity in 0…1 for the whole shape; empty when the
/// file colours no more than its faces.
@property (nonatomic, readonly) NSArray<NSNumber *> *color;
/// Eleven doubles per coloured face: a point on the face, its outward
/// normal, red, green, blue, opacity, and the face's area in mm².
@property (nonatomic, readonly) NSData *faces;
@end

/// Opaque handle to a world-space OCCT solid (`TopoDS_Shape`). Reference type;
/// the underlying B-rep is freed on dealloc and is immutable after creation, so
/// it is safe to pass across the kernel/render boundary.
@interface OCCTShape : NSObject
@end

/// Prepared per-drag plans: immutable after creation, caching selection-specific
/// edge/face resolution, adjacency maps, and (for Reblend) the defeatured body
/// across consecutive drag frames.
@interface OCCTBlendPlan : NSObject
@end

@interface OCCTShellPlan : NSObject
@end

@interface OCCTOffsetFacePlan : NSObject
@end

@interface OCCTReblendPlan : NSObject
@end

/// Cooperative cancellation handle checked alongside the kernel deadline inside
/// `M3DDeadlineProgress` (lock-free atomic read, safe under `SetRunParallel`).
@interface OCCTCancelToken : NSObject
- (void)cancel;
@property (nonatomic, readonly) BOOL isCancelled;
@end

/// Why a kernel op ended the way it did. Every mutating op used to collapse
/// all of its failure modes into one nil — "no edge matched the pick", "the
/// radius is too big for the geometry", "OCCT built half of what you asked
/// and we threw it away" all looked identical, so the UI could only guess at
/// a message. Callers allocate one of these, pass it in, and read it back;
/// nil is accepted everywhere for callers that don't care.
typedef NS_ENUM(NSInteger, OCCTOpCode) {
    OCCTOpCodeOK = 0,
    /// No edge/face lay within tolerance of the picked points (or none of the
    /// matched ones was usable — `detail` says which).
    OCCTOpCodeNoTargetMatched = 1,
    /// The op succeeded on some targets and failed on others. The partial
    /// shape is DISCARDED — `failedCount` of `requestedCount` failed.
    OCCTOpCodePartialResult = 2,
    /// The op reported success but its result failed `BRepCheck_Analyzer`
    /// even after one healing attempt, or flunked a sanity check.
    OCCTOpCodeInvalidResult = 3,
    /// The op succeeded but produced `solidCount` (> 1) disjoint solids.
    /// The shape IS returned; callers decide whether that's acceptable.
    OCCTOpCodeMultiSolid = 4,
    /// The kernel declined the inputs or threw before producing a result.
    OCCTOpCodeKernelRefused = 5,
    /// The op was abandoned at its kernel deadline (`detail` says so): not a
    /// final refusal, a longer deadline may still get there.
    OCCTOpCodeTimedOut = 6,
};

@interface OCCTOpStatus : NSObject
@property (nonatomic) OCCTOpCode code;
/// Short machine-ish diagnostic ("2 of 6 edges failed to blend"). Input for
/// building a user-facing message, not the message itself.
@property (nonatomic, copy, nullable) NSString *detail;
@property (nonatomic) NSInteger failedCount;
@property (nonatomic) NSInteger requestedCount;
@property (nonatomic) NSInteger solidCount;
@end

/// Kernel-history ancestry of an op result (docs/TOPO_NAMING_HISTORY_DESIGN.md
/// step 1): which input sub-shape each result FACE came from, from OCCT's own
/// Modified()/Generated() history — never geometric resemblance. Caller
/// allocates and passes in, like `OCCTOpStatus`; the bridge fills it.
///
/// `rows` is packed int32s, 5 per row:
///   resultFaceIndex, inputOrdinal, inputKind, inputSubshapeIndex, relation
/// `resultFaceIndex` is 1-based into the RESULT's indexed face map — the same
/// numbering the render mesh's `faceIndices` channel and the health report
/// use. `inputSubshapeIndex` is 1-based into input `inputOrdinal`'s indexed
/// map of `inputKind` (0 = face, 1 = edge), over the operand AS THE KERNEL
/// CONSUMED IT (after any operand heal). `relation`: 0 = the input face
/// survives untouched, 1 = modified, 2 = generated.
///
/// Every row is validated against the final shape before it is emitted —
/// OCCT history can report phantoms that never reach the result (measured in
/// FreeCAD's revolve), and a wrong ancestor is worse than a missing one. So
/// a face with NO rows means "history doesn't know"; consumers fall back to
/// signature matching, which stays mandatory.
@interface OCCTShapeHistory : NSObject
@property (nonatomic) NSInteger rowCount;
@property (nonatomic, copy) NSData *rows;  // int32 x 5 x rowCount
/// A post-history heal rebuilt the result. Surviving rows are still valid
/// (each was checked against the FINAL shape), but coverage may have holes.
@property (nonatomic) BOOL truncatedByHeal;
@end

/// Orthonormal sketch-plane basis: world = origin + xAxis·x + yAxis·y + normal·z.
@interface OCCTPlaneBasis : NSObject
- (instancetype)initWithOriginX:(double)ox originY:(double)oy originZ:(double)oz
                         xAxisX:(double)xx xAxisY:(double)xy xAxisZ:(double)xz
                         yAxisX:(double)yx yAxisY:(double)yy yAxisZ:(double)yz
                        normalX:(double)nx normalY:(double)ny normalZ:(double)nz;
@end

@interface OCCTBridge : NSObject

/// OCCT version string (e.g. "7.8.1") — proves the library linked and runs.
+ (NSString *)occtVersion;

/// Run `block` on the current thread with `token` bound to thread-local kernel
/// progress indicators (`M3DDeadlineProgress`), restoring the prior token on exit.
+ (void)runWithCancelToken:(nullable OCCTCancelToken *)token
                     block:(void (NS_NOESCAPE ^)(void))block;

/// Whether `shape` has already passed `BRepCheck_Analyzer` (or was healed and
/// validated). Shapes produced while preview validation is skipped report `NO`
/// until promoted by `ensureValidShape:status:`.
+ (BOOL)isKnownValidShape:(OCCTShape *)shape;

/// Validate `shape` (healing once with `ShapeFix_Shape` if needed) unless it is
/// already known-valid. Returns `shape` itself if already valid, a new healed
/// shape if repaired, or `nil` with `OCCTOpCodeInvalidResult` /
/// `OCCTOpCodeKernelRefused`.
+ (nullable OCCTShape *)ensureValidShape:(OCCTShape *)shape
                                  status:(nullable OCCTOpStatus *)status;

/// Run `block` on the current thread with post-op `BRepCheck_Analyzer` /
/// `ShapeFix_Shape` skipped in blends, booleans, and `offsetFacesOfShape:`.
+ (void)runWithPreviewValidationSkipped:(void (NS_NOESCAPE ^)(void))block;

/// Build a box of the given edge length, tessellate it, and report triangle
/// count + exact volume. Volume should be size³.
+ (OCCTMeshResult *)meshBoxWithSize:(double)size;

/// Build a circle (radius `r`) on the XY plane, make a planar face, and extrude
/// it `height` along +Z into a solid. Returns the analytic face-type histogram:
/// a true cylinder is 2 planar caps + 1 cylindrical side + 0 other — the direct
/// proof the kernel keeps circles analytic instead of faceting them.
+ (OCCTFaceTypeCounts *)extrudeCircleFaceCountsWithRadius:(double)r
                                                   height:(double)height;

/// Build a true cylinder (analytic B-rep) centered at (`cx`,`cy`) in plane-local
/// space, spanning z ∈ [`zMin`,`zMax`], and tessellate it with SMOOTH normals.
/// `angularDeflection` (radians) controls how many facets wrap the circle
/// (smaller = rounder); `linearDeflection` bounds chord error. Returns a mesh in
/// plane-local coordinates — the caller maps it to world with the sketch-plane
/// basis. This is what makes an extruded circle render round.
+ (OCCTRenderMesh *)cylinderRenderMeshWithCenterX:(double)cx
                                          centerY:(double)cy
                                           radius:(double)r
                                             zMin:(double)zMin
                                             zMax:(double)zMax
                                 angularDeflection:(double)angularDeflection
                                  linearDeflection:(double)linearDeflection;

// MARK: - B-rep source of truth (extrude → boolean → render)

/// Build a world-space extruded solid from a closed profile. `outerLoop` is
/// packed doubles (x,y pairs) in plane-local coords; if `isCircle` an ANALYTIC
/// circle edge is used instead (→ a true cylinder). `holes` are inner boundary
/// loops (packed doubles). The solid spans plane-local z ∈ [`zMin`,`zMax`], then
/// is mapped to world by `basis`. Returns nil if the profile is degenerate.
/// `holeCircles`, when present, is 3 doubles PER HOLE (centre x, centre y,
/// radius) parallel to `holes`; a radius <= 0 means "not a circle, use the
/// polyline". A hole that IS a circle becomes an analytic cylindrical wall
/// instead of the tessellation it was drawn with — without this a plate with a
/// Ø8 hole comes back with a 64-sided bore that only looks round.
/// `outerConic` / `holeConics` describe a boundary that is one exact curve:
/// 5 packed doubles — `cx, cy, rx, ry, rotation` — where `rx`/`ry` are the
/// semi-axes in either order and a non-positive `rx` means "no conic here".
/// Equal semi-axes build a `gp_Circ`, unequal a `gp_Elips`. `holeConics` is
/// one such entry per hole, parallel to `holes`.
///
/// `outerSegments` / `holeSegments` describe a boundary EXACTLY, for loops
/// that contain an arc: 7 packed doubles per edge —
/// `isArc, x1, y1, x2, y2, midX, midY` — where `isArc` > 0.5 means a circular
/// arc from (x1,y1) to (x2,y2) passing through (midX,midY), and anything else
/// is a straight line (the mid pair is then ignored). Nil or empty falls back
/// to the polyline, which is already exact for an all-straight loop. A conic
/// wins over both, and every fallback is per-wire: one unusable boundary uses
/// its polyline without affecting the others.
+ (nullable OCCTShape *)extrudedShapeWithOuterLoop:(NSData *)outerLoop
                                        outerConic:(nullable NSData *)outerConic
                                             holes:(NSArray<NSData *> *)holes
                                        holeConics:(nullable NSData *)holeConics
                                     outerSegments:(nullable NSData *)outerSegments
                                      holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                              zMin:(double)zMin
                                              zMax:(double)zMax
                                             basis:(OCCTPlaneBasis *)basis;

/// `extrudedShapeWithOuterLoop:` that also reports per-face ancestry.
/// Identical result for identical inputs — `history` is fill-only.
///
/// Extrude row convention (documented here because the packed format is
/// shared with the boolean): `inputOrdinal` is the LOOP — 0 = outer,
/// 1…N = holes in argument order. Wall faces: `inputKind` 1 (edge),
/// `inputSubshapeIndex` = 1-based edge ordinal within that loop's wire in
/// construction order (polyline point-pair order / segment order / 1 for a
/// conic), relation 2 (generated). Cap faces: `inputOrdinal` 0, `inputKind`
/// 0 (face), `inputSubshapeIndex` 1 = start cap (at zMin) and 2 = end cap,
/// relation 1 (the profile face's own images). Composed across the
/// plane-local → world transform hop; every row validated against the final
/// shape.
+ (nullable OCCTShape *)extrudedShapeWithOuterLoop:(NSData *)outerLoop
                                        outerConic:(nullable NSData *)outerConic
                                             holes:(NSArray<NSData *> *)holes
                                        holeConics:(nullable NSData *)holeConics
                                     outerSegments:(nullable NSData *)outerSegments
                                      holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                              zMin:(double)zMin
                                              zMax:(double)zMax
                                             basis:(OCCTPlaneBasis *)basis
                                           history:(nullable OCCTShapeHistory *)history;

/// Extrude a planar face of `shape` (picked near `x,y,z`) directly along
/// `nx,ny,nz` from `zMin` to `zMax`, preserving exact analytic boundaries
/// (arcs, circles, ellipses, splines) instead of re-building from a tessellated
/// polyline. Returns nil when the face is not planar or fails to extrude.
+ (nullable OCCTShape *)extrudedPlanarFaceOfShape:(OCCTShape *)shape
                                         atPointX:(double)x y:(double)y z:(double)z
                                        tolerance:(double)tolerance
                                          normalX:(double)nx y:(double)ny z:(double)nz
                                             zMin:(double)zMin
                                             zMax:(double)zMax;

/// Revolve a profile about a WORLD-space axis.
///
/// Profile arguments match `extrudedShapeWithOuterLoop:` exactly and are built
/// into the same face, so a circle revolves as a torus rather than as a
/// 48-sided approximation of one. `axis` is 6 packed doubles — origin xyz then
/// direction xyz. `angle` is radians; a full turn is 2π.
+ (nullable OCCTShape *)revolvedShapeWithOuterLoop:(NSData *)outerLoop
                                        outerConic:(nullable NSData *)outerConic
                                             holes:(NSArray<NSData *> *)holes
                                        holeConics:(nullable NSData *)holeConics
                                     outerSegments:(nullable NSData *)outerSegments
                                      holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                             basis:(OCCTPlaneBasis *)basis
                                              axis:(NSData *)axis
                                             angle:(double)angle;

/// Revolve/sweep with ancestry (fill-only `history`, same extrude row
/// convention: walls Generated per wire edge, caps = the profile face's
/// start/end images — a full revolve has none, which the in-result gate
/// handles for free).
+ (nullable OCCTShape *)revolvedShapeWithOuterLoop:(NSData *)outerLoop
                                        outerConic:(nullable NSData *)outerConic
                                             holes:(NSArray<NSData *> *)holes
                                        holeConics:(nullable NSData *)holeConics
                                     outerSegments:(nullable NSData *)outerSegments
                                      holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                             basis:(OCCTPlaneBasis *)basis
                                              axis:(NSData *)axis
                                             angle:(double)angle
                                           history:(nullable OCCTShapeHistory *)history;
+ (nullable OCCTShape *)sweptShapeWithOuterLoop:(NSData *)outerLoop
                                     outerConic:(nullable NSData *)outerConic
                                          holes:(NSArray<NSData *> *)holes
                                     holeConics:(nullable NSData *)holeConics
                                  outerSegments:(nullable NSData *)outerSegments
                                   holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                          basis:(OCCTPlaneBasis *)basis
                                          spine:(NSData *)spine
                                          helix:(nullable NSData *)helix
                                        history:(nullable OCCTShapeHistory *)history;

/// Revolve with elevation: the profile follows an exact SCREW motion about a
/// WORLD-space axis lying in its plane. At sweep angle t in [0, angle] every
/// point is turned by t about the axis and moved along it by
/// `elevation * t / angle`, so the section stays in the half-plane through
/// the axis the whole way (it is never turned square to the coil). Profile
/// arguments and `axis` (6 packed doubles) match the revolve. `angle` is
/// radians and SIGNED (right-handed about the axis direction); `elevation`
/// is mm, SIGNED along the axis direction. A zero elevation is a plain
/// revolve. Holes are swept as separate tubes and cut out. Fills `history`
/// like the sweep (walls per profile edge, both caps). Nil on refusal.
+ (nullable OCCTShape *)coiledShapeWithOuterLoop:(NSData *)outerLoop
                                      outerConic:(nullable NSData *)outerConic
                                           holes:(NSArray<NSData *> *)holes
                                      holeConics:(nullable NSData *)holeConics
                                   outerSegments:(nullable NSData *)outerSegments
                                    holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                           basis:(OCCTPlaneBasis *)basis
                                            axis:(NSData *)axis
                                           angle:(double)angle
                                       elevation:(double)elevation
                                         history:(nullable OCCTShapeHistory *)history;

/// Loft through ordered section profiles, each on its own plane.
///
/// `sections` is one dictionary-free parallel set of arrays: every index i
/// describes one section exactly as the extrude arguments describe a profile.
/// Holes are not supported here (OCCT's ThruSections takes one wire per
/// section); a section's inner loops are ignored, which the caller must know.
+ (nullable OCCTShape *)loftedShapeWithOuterLoops:(NSArray<NSData *> *)outerLoops
                                      outerConics:(NSArray<NSData *> *)outerConics
                                    outerSegments:(NSArray<NSData *> *)outerSegments
                                           bases:(NSArray<OCCTPlaneBasis *> *)bases;

+ (nullable OCCTShape *)loftedShapeWithOuterLoops:(NSArray<NSData *> *)outerLoops
                                      outerConics:(NSArray<NSData *> *)outerConics
                                    outerSegments:(NSArray<NSData *> *)outerSegments
                                           bases:(NSArray<OCCTPlaneBasis *> *)bases
                                          history:(nullable OCCTShapeHistory *)history;

/// `ruled`: straight bands between consecutive sections (a three-section
/// symmetric draft is then exactly two frustums back to back) instead of
/// ThruSections' smooth surface through all of them, which bulges past the
/// middle section — 6.5 % of volume on a 5° symmetric draft (2026-09-02).
/// The history then names the walls of EVERY band from its section's edges.
+ (nullable OCCTShape *)loftedShapeWithOuterLoops:(NSArray<NSData *> *)outerLoops
                                      outerConics:(NSArray<NSData *> *)outerConics
                                    outerSegments:(NSArray<NSData *> *)outerSegments
                                           bases:(NSArray<OCCTPlaneBasis *> *)bases
                                            ruled:(BOOL)ruled
                                          history:(nullable OCCTShapeHistory *)history;

/// Sweep a profile along a polyline spine.
///
/// `spine` is 3 doubles per point in WORLD space. The profile is built on its
/// own plane and swept with `BRepOffsetAPI_MakePipe`.
+ (nullable OCCTShape *)sweptShapeWithOuterLoop:(NSData *)outerLoop
                                     outerConic:(nullable NSData *)outerConic
                                          holes:(NSArray<NSData *> *)holes
                                     holeConics:(nullable NSData *)holeConics
                                  outerSegments:(nullable NSData *)outerSegments
                                   holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                          basis:(OCCTPlaneBasis *)basis
                                          spine:(NSData *)spine;

/// Sweep a profile along an EXACT path of lines, arcs and splines.
///
/// `basis` is the section where the path starts, already in place and (unless
/// `fixed`) square to it: nothing is turned or moved here. `path` is one
/// record per piece, world space: kind (0 line, 1 arc, 2 spline), then 6
/// doubles (start, end), 9 (start, point halfway, end), or the span count n,
/// n knot intervals and 3n + 1 poles. `fixed` keeps the section's
/// orientation; `roundCorners` rounds the outside of a corner instead of
/// mitring it. One loop only: holes are swept apart and cut. Nil on refusal.
+ (nullable OCCTShape *)pipedShapeWithOuterLoop:(NSData *)outerLoop
                                     outerConic:(nullable NSData *)outerConic
                                  outerSegments:(nullable NSData *)outerSegments
                                          basis:(OCCTPlaneBasis *)basis
                                           path:(NSData *)path
                                          fixed:(BOOL)fixed
                                   roundCorners:(BOOL)roundCorners
                                        history:(nullable OCCTShapeHistory *)history;

/// Solid through copies of ONE profile, each placed by an affine map: 9
/// doubles per section (origin, image of local x, image of local y). The maps
/// may turn, scale and shear. `ruled` runs straight between sections, else
/// the walls are smooth through all of them. Nil on refusal.
+ (nullable OCCTShape *)skinnedShapeWithOuterLoop:(NSData *)outerLoop
                                       outerConic:(nullable NSData *)outerConic
                                    outerSegments:(nullable NSData *)outerSegments
                                         sections:(NSData *)sections
                                            ruled:(BOOL)ruled;

/// The rounded outside of a sweep's corner: the part of the profile (placed
/// as in `skinnedShape…`, one section) on the `outward` side of the pivot,
/// revolved by `angle` about `axis` through the pivot. `bend` is 9 doubles:
/// pivot, axis, outward. `empty` is set when no part lies on that side.
+ (nullable OCCTShape *)bendShapeWithOuterLoop:(NSData *)outerLoop
                                    outerConic:(nullable NSData *)outerConic
                                 outerSegments:(nullable NSData *)outerSegments
                                       section:(NSData *)section
                                          bend:(NSData *)bend
                                         angle:(double)angle
                                         empty:(BOOL *)empty;

/// Build a primitive matching Euclid's conventions exactly (base sits on y=0;
/// cylinder axis is +Y), so the B-rep coincides with the Euclid CSG mesh.
/// `kind`: 0 = box (a=width, b=depth, c=height), 1 = cylinder (a=radius,
/// b=height), 2 = sphere (a=radius). `transform` is 12 packed doubles
/// (row-major 3×4 placement) or nil for identity.
+ (nullable OCCTShape *)primitiveShapeOfKind:(NSInteger)kind
                                           a:(double)a
                                           b:(double)b
                                           c:(double)c
                                   transform:(nullable NSData *)transform;

/// Apply a rigid placement to a solid. `transform` is 12 packed doubles
/// (row-major 3×4). Needed because a `Body` carries its own transform, which
/// must be baked in before two solids can be booleaned in a common space.
/// Reflect a shape in the PLANE through `origin` with the given `normal`.
///
/// Separate from `transformedShape:` because a reflection cannot be expressed
/// as a `Transform3D` at all — that type is translation + a rotation
/// quaternion + a single uniform scale, and a plane mirror is none of those
/// (a negative uniform scale is a POINT reflection, which is a different
/// transform). `gp_Trsf::SetMirror(gp_Ax2)` does it properly.
+ (nullable OCCTShape *)mirroredShape:(OCCTShape *)shape
                              originX:(double)ox
                              originY:(double)oy
                              originZ:(double)oz
                              normalX:(double)nx
                              normalY:(double)ny
                              normalZ:(double)nz;

/// Non-uniformly scale a shape about `(ox, oy, oz)` by `(sx, sy, sz)`.
/// Uses `gp_GTrsf` with `BRepBuilderAPI_GTransform(..., copy = Standard_True)`
/// so the input shape is never mutated.
+ (nullable OCCTShape *)nonUniformlyScaledShape:(OCCTShape *)shape
                                         originX:(double)ox
                                         originY:(double)oy
                                         originZ:(double)oz
                                          scaleX:(double)sx
                                          scaleY:(double)sy
                                          scaleZ:(double)sz;

+ (nullable OCCTShape *)transformedShape:(OCCTShape *)shape
                                  matrix:(NSData *)transform;

/// A deep copy: fresh TShapes AND copied curves and surfaces, without
/// triangulations (the copy is meshed afresh), so work on the copy never
/// touches anything the original shares with the document. Nil when the
/// copy fails.
+ (nullable OCCTShape *)deepCopiedShape:(OCCTShape *)shape;

/// Merge faces that lie on the SAME underlying surface, and the edges between
/// them. A fuse of two solids meeting on a shared plane leaves both original
/// faces plus the seam edge, so a box extended by a prism comes back with ten
/// planar faces instead of six — geometrically right, topologically wrong, and
/// the spurious edges are selectable and blendable. Nil on failure; callers
/// keep the un-unified solid, which is still valid.
+ (nullable OCCTShape *)unifiedShape:(OCCTShape *)shape;

/// Boolean of two world-space shapes. `op`: 0 = union (fuse), 1 = subtract
/// (cut a from ... i.e. a − b), 2 = intersect (common). Nil on failure.
///
/// Hardened per the FreeCAD boolean pattern (docs/FREECAD_PLAYBOOK.md B1):
/// both operands are validity-checked (with one healing attempt) before OCCT
/// sees them, the builder runs non-destructive with a fuzzy tolerance derived
/// from the operands' combined extent (retried once at 10×), and a
/// single-solid result is unwrapped from its compound, unified
/// (`ShapeUpgrade_UnifySameDomain`) and validated before it is returned — so
/// downstream shell/fillet receive in-contract input. A result of several
/// disjoint solids is returned as-is with `OCCTOpCodeMultiSolid` in `status`.
+ (nullable OCCTShape *)booleanOfShape:(OCCTShape *)a
                             withShape:(OCCTShape *)b
                                    op:(NSInteger)op
                                status:(nullable OCCTOpStatus *)status;

/// `booleanOfShape:` that also reports per-face ancestry. Identical result
/// for identical inputs — `history` is fill-only, composed across BOTH hops
/// of the pipeline: the boolean builder's own Modified()/Generated(), then
/// `ShapeUpgrade_UnifySameDomain::History()` for faces the seam merge
/// rewrote. Input ordinal 0 = `a` (target), 1 = `b` (tool).
+ (nullable OCCTShape *)booleanOfShape:(OCCTShape *)a
                             withShape:(OCCTShape *)b
                                    op:(NSInteger)op
                                status:(nullable OCCTOpStatus *)status
                               history:(nullable OCCTShapeHistory *)history;

/// Multi-tool variant of `booleanOfShape:withShape:op:status:history:`.
/// Input ordinal 0 = `a` (target), 1..N = `tools[0..N-1]`. Multi-tool
/// intersect (`tools.count > 1 && op == 2`) is refused cleanly because OCCT
/// `BOPAlgo_COMMON` computes `A ∩ (⋃ tools)`, not `(A ∩ B) ∩ C`.
+ (nullable OCCTShape *)booleanOfShape:(OCCTShape *)a
                            withShapes:(NSArray<OCCTShape *> *)tools
                                    op:(NSInteger)op
                                status:(nullable OCCTOpStatus *)status
                               history:(nullable OCCTShapeHistory *)history;

/// Remove the faces nearest `worldPoints` and heal the result
/// (`BRepAlgoAPI_Defeaturing`) — spec §4.16 Delete Face. A face counts as picked
/// when a sample on it lies within `tolerance` of a point. Nil when nothing
/// matched or the solid couldn't be healed (OCCT refuses when removal would
/// leave an unclosable gap), so callers can report a recoverable failure —
/// `status` says which of those it was.
+ (nullable OCCTShape *)defeaturedShape:(OCCTShape *)shape
                                 atWorldPoints:(NSData *)worldPoints
                                     tolerance:(double)tolerance
                                        status:(nullable OCCTOpStatus *)status;

/// Analytic face-type histogram of any solid — the check that geometry stayed
/// exact through an operation (e.g. a filleted cylinder keeps ONE cylindrical
/// wall and gains a curved blend face).
+ (OCCTFaceTypeCounts *)faceTypeCountsOfShape:(OCCTShape *)shape;

/// The poles (x,y pairs) of the B-spline edge the kernel builds for a sketch
/// spline through `xy` (x,y pairs) — the cross-language pin for
/// `CatmullRomBezier` (docs/SPLINE_PROFILE_DESIGN.md): a Swift test compares
/// them pole for pole with the Swift conversion. Nil if the edge cannot be built.
+ (nullable NSData *)splineEdgePolesForPoints:(NSData *)xy closed:(BOOL)closed;

/// Round the edges that pass near `worldPoints` to `radius`
/// (`BRepFilletAPI_MakeFillet`). `worldPoints` is packed doubles (x,y,z triples)
/// — typically the midpoints of the mesh edges the user picked. An edge counts
/// as picked when any sample along it lies within `tolerance` of a point.
///
/// Because a tessellated rim is many mesh segments but ONE analytic edge, this
/// gives tangent-chain propagation for free: picking a single segment of a
/// cylinder's rim rounds the entire circular edge. Nil if nothing matched or
/// the blend failed — `status` distinguishes "no edge there", "radius too big
/// for N of M edges" (a partial build is DISCARDED, never returned) and "the
/// result didn't validate". Picked edges are pre-qualified first: degenerate
/// edges, seams, free edges and tangent-continuous edges are refused up front
/// (docs/FREECAD_PLAYBOOK.md F1/F2) instead of being handed to ChFi3d, which
/// crashes or silently no-ops on them.
+ (nullable OCCTShape *)filletedShape:(OCCTShape *)shape
                        atWorldPoints:(NSData *)worldPoints
                               radius:(double)radius
                            tolerance:(double)tolerance
                               status:(nullable OCCTOpStatus *)status;

/// Bevel the edges near `worldPoints` by `distance`
/// (`BRepFilletAPI_MakeChamfer`) — the chamfer half of spec §4.3. Same
/// edge-matching, pre-qualification, post-validation and tangent-chain
/// behaviour as `filletedShape:`.
+ (nullable OCCTShape *)chamferedShape:(OCCTShape *)shape
                        atWorldPoints:(NSData *)worldPoints
                             distance:(double)distance
                            tolerance:(double)tolerance
                                status:(nullable OCCTOpStatus *)status;

/// Offset Face (spec §4.2, the default tool for a picked face): move
/// the faces nearest `worldPoints` — and, when `includeTangent`, every face
/// joined to them across a tangent (G1) edge — `distance` along their own
/// outward normals, and let the neighbouring faces extend or trim to meet
/// them. No Boolean: the solid is re-made by `BRepOffset_MakeOffset` with a
/// zero offset everywhere else, so a cylinder's radius, a fillet's radius
/// and a cone's offset change analytically. Positive adds material. Nil when
/// nothing matched, OCCT refused the offset, or the result failed validity
/// or moved material the wrong way — `status` says which. `history`
/// reports offset faces as `modified`, so element names survive.
/// `deadlineSeconds` bounds the WHOLE op, every join attempt and the C0
/// retry together (<= 0: the constructive-op default); a live preview passes
/// a short one so a refused drag frame cannot hold the main thread.
+ (nullable OCCTShape *)offsetFacesOfShape:(OCCTShape *)shape
                             atWorldPoints:(NSData *)worldPoints
                                  distance:(double)distance
                                 tolerance:(double)tolerance
                            includeTangent:(BOOL)includeTangent
                           deadlineSeconds:(double)deadlineSeconds
                                    status:(nullable OCCTOpStatus *)status
                                   history:(nullable OCCTShapeHistory *)history;

/// The radius of the blend (fillet) face nearest `worldPoint`, or 0 when
/// that face is not a blend. A blend here is a TORUS face, or a CYLINDER
/// face tangent to two or more neighbours along straight edges (a hole's
/// wall meets its rounded rims along circles, and is not one), that touches
/// at least two faces it is tangent to.
+ (double)blendRadiusOfShape:(OCCTShape *)shape
                atWorldPoint:(NSData *)worldPoint
                   tolerance:(double)tolerance;

/// The centre line of the cylindrical blend (round) nearest `worldPoint`:
/// six doubles, the axis's two ends where the round starts and stops along
/// it — what Offset Face draws through a picked round. Nil when that face is
/// not a cylindrical blend.
+ (nullable NSData *)blendAxisOfShape:(OCCTShape *)shape
                         atWorldPoint:(NSData *)worldPoint
                            tolerance:(double)tolerance;

/// Offset Face's Radius / Diameter on a blend: give the blend
/// faces nearest `worldPoints` — with every blend face of the same radius
/// tangent to them — the new `radius`, keeping them tangent to the faces
/// they round. The blends are removed (`BRepAlgoAPI_Defeaturing`, the
/// supports extend back to their sharp edges) and those edges are filleted
/// again. Nil when a pick is not a blend, the radius is not positive, or
/// the new blend does not build or validate — `status` says which.
+ (nullable OCCTShape *)reblendedShape:(OCCTShape *)shape
                         atWorldPoints:(NSData *)worldPoints
                                radius:(double)radius
                             tolerance:(double)tolerance
                       deadlineSeconds:(double)deadlineSeconds
                                status:(nullable OCCTOpStatus *)status;

/// The 1-based face indices (the shared `TopExp::MapShapes` numbering) an
/// Offset Face at `worldPoints` would move: the picked faces plus, when
/// `includeTangent`, their tangent chain. Packed `Int32`s; empty when
/// nothing matched.
+ (NSData *)offsetFaceIndicesOfShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                           tolerance:(double)tolerance
                      includeTangent:(BOOL)includeTangent;

/// Hollow a solid to a wall of `thickness`, opening the faces near
/// `worldPoints` (`BRepOffsetAPI_MakeThickSolid`) — spec §4.4 Shell. Pass an
/// empty `worldPoints` for a fully-enclosed hollow. Correct on CURVED walls,
/// unlike the mesh inset approximation. Nil when OCCT can't offset the solid
/// (thickness out of the valid range) or the result fails validation/the
/// volume-must-shrink sanity check — `status` says which. `sharpCorners`
/// joins the offset faces by intersection (mitred) instead of arcs; inward
/// it falls back to arcs when that fails, outward it refuses.
+ (nullable OCCTShape *)shelledShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                           thickness:(double)thickness
                           tolerance:(double)tolerance
                        sharpCorners:(BOOL)sharpCorners
                              status:(nullable OCCTOpStatus *)status;

/// Fast (< 2 ms) upper-bound estimate of the maximum inward shell thickness
/// for `shape` with the given open faces: open-face-aware bounding box span
/// tightened by the minimum inward principal radius of curvature on major
/// curved faces (>= 10% of non-open area, so small fillets never falsely cap).
/// Returns 0 when unknown.
+ (double)estimatedInwardShellCapForShape:(OCCTShape *)shape
                            atWorldPoints:(NSData *)worldPoints
                                tolerance:(double)tolerance;

/// Returns a conservative inward shell thickness upper bound (`hi`, confirmed
/// failing via bisection over real `M3DShellPrepared` builds including
/// `M3DShellHasFoldedOffset`) so callers never wrongly refuse a buildable
/// thickness. Respects thread cancellation (`OCCTCancelToken`) and a bounded
/// wall-clock budget. Returns 0 when unknown, cancelled, or budget-exhausted.
+ (double)maxInwardShellThicknessForShape:(OCCTShape *)shape
                            atWorldPoints:(NSData *)worldPoints
                                tolerance:(double)tolerance
                             sharpCorners:(BOOL)sharpCorners;

/// The tool solid of a planar-face push/pull, for the caller to fuse or cut
/// with the existing boolean (`FeatureGraph.evalPushPull`): the picked face's
/// own prism, `distance` along its outward normal — exact, so a face bounded
/// by arcs pulls out a true cylinder wall, not facets. A negative distance
/// builds the prism INTO the body for the caller to subtract, so only the
/// material under the face goes, not everything above the moved plane (an
/// imprinted region pushes in as a pocket). `point` must lie on the face.
/// Nil when no PLANAR face with this outward normal is under the point.
+ (nullable OCCTShape *)pushPullToolForShape:(OCCTShape *)shape
                                      pointX:(double)px pointY:(double)py pointZ:(double)pz
                                     normalX:(double)nx normalY:(double)ny normalZ:(double)nz
                                    distance:(double)distance
                                   tolerance:(double)tolerance
                                      status:(nullable OCCTOpStatus *)status;

/// The body with every round (a cylindrical blend along a straight edge)
/// TANGENT to the planar face under `point` removed (`BRepAlgoAPI_Defeaturing`),
/// so the face runs out to the sharp edge the round replaced — for a
/// push/pull that should carry the rounded edge along with the face, as
/// Offset Face does elsewhere. Only rounds whose far face is square to the
/// face qualify (then the sharp edge moves with the face; a leaning far face
/// leaves no single edge to round again). For each round removed, `corners`
/// gets the sharp edge's midpoint (3 doubles) and `radii` its radius (1
/// double), for the caller to round the moved edge again. Nil (status `noTargetMatched`)
/// when no round is tangent to the face — the plain push/pull applies.
+ (nullable OCCTShape *)removingRoundsTangentToFaceOfShape:(OCCTShape *)shape
                                                    pointX:(double)px pointY:(double)py pointZ:(double)pz
                                                   normalX:(double)nx normalY:(double)ny normalZ:(double)nz
                                                 tolerance:(double)tolerance
                                                   corners:(NSMutableData *)corners
                                                     radii:(NSMutableData *)radii
                                                    status:(nullable OCCTOpStatus *)status
    NS_SWIFT_NAME(removingRoundsTangentToFace(of:pointX:pointY:pointZ:normalX:normalY:normalZ:tolerance:corners:radii:status:));

/// Exact face draft (`BRepOffsetAPI_DraftAngle`): every face with a sample
/// within `tolerance` of a picked point is tilted by `angleRadians` about its
/// intersection with the neutral plane, pulled along `direction` — a casting's
/// taper as an analytic solid, where the mesh path (`KernelOps.draftFace`)
/// only shears render polygons. A positive angle NARROWS the body away from
/// the neutral plane along the pull direction, the same sign the mesh path
/// uses. Nil when a face cannot take the draft or the result fails
/// validation — `status` says which.
+ (nullable OCCTShape *)draftedShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                        angleRadians:(double)angleRadians
                          directionX:(double)dx directionY:(double)dy directionZ:(double)dz
                      neutralOriginX:(double)ox neutralOriginY:(double)oy neutralOriginZ:(double)oz
                      neutralNormalX:(double)nx neutralNormalY:(double)ny neutralNormalZ:(double)nz
                           tolerance:(double)tolerance
                              status:(nullable OCCTOpStatus *)status;

/// Every vertex of the body's (single) solid, packed xyz doubles in
/// indexed-map order: vertex `i` of `shapeByTransformingVertices:` is the
/// i-th triple here. Empty for a nil or empty shape.
+ (NSData *)vertexPositionsOfShape:(OCCTShape *)shape;

/// Face deformation kept exact (Move / Scale / Rotate Face): the vertices
/// named by `vertexIndices` (packed int32, 0-based into
/// `vertexPositionsOfShape:`) move by the similarity `matrix` (12 doubles,
/// row-major 3 × 4: rotation·scale | translation), and the solid is rebuilt
/// around them with its topology unchanged — the B-rep twin of the mesh
/// path's "move the face's vertices, the walls follow".
///
/// A face whose vertices ALL move is carried by the transform whole (curved
/// edges and holes included). A face with SOME moved vertices must be planar,
/// its moved-to-fixed edges straight, and it must still be planar afterwards
/// (a prism wall under a lateral move, scale or edge-parallel tilt is; a
/// twisted wall is not); it gets a new plane through its new corners. Faces
/// with no moved vertex are kept as they are. Nil, with `status` saying why,
/// when a face would have to bend or the result fails validation — the
/// caller falls back to the mesh deform.
+ (nullable OCCTShape *)shapeByTransformingVertices:(OCCTShape *)shape
                                      vertexIndices:(NSData *)vertexIndices
                                             matrix:(NSData *)matrix
                                          tolerance:(double)tolerance
                                             status:(nullable OCCTOpStatus *)status;

/// Identity-addressed blends (docs/TOPO_NAMING_HISTORY_DESIGN.md step 4b):
/// same pre-qualification, per-edge checks and validation as the
/// point-matched entries — the two share one implementation — but edges are
/// chosen by 1-based indexed-map position (the numbering
/// `edgeFaceAdjacencyOfShape:` reports) instead of nearest-to-a-point. An
/// out-of-range index fails the WHOLE op: identity addressing that silently
/// blended a subset would be worse than failing.
+ (nullable OCCTShape *)filletedShape:(OCCTShape *)shape
                          edgeIndices:(NSData *)edgeIndices
                               radius:(double)radius
                               status:(nullable OCCTOpStatus *)status
                              history:(nullable OCCTShapeHistory *)history;
+ (nullable OCCTShape *)chamferedShape:(OCCTShape *)shape
                           edgeIndices:(NSData *)edgeIndices
                              distance:(double)distance
                                status:(nullable OCCTOpStatus *)status
                               history:(nullable OCCTShapeHistory *)history;

/// Prepared per-drag plan entry points (TOOL_SPEED_PLAN Step 4): resolve the
/// selection and drag-invariant topology/defeaturing once per drag so each
/// preview frame redoes only the distance/radius/thickness-dependent op.
+ (nullable OCCTBlendPlan *)prepareBlendPlanForShape:(OCCTShape *)shape
                                         edgeIndices:(NSData *)edgeIndices
                                              status:(nullable OCCTOpStatus *)status;
+ (nullable OCCTBlendPlan *)prepareBlendPlanForShape:(OCCTShape *)shape
                                       atWorldPoints:(NSData *)worldPoints
                                           tolerance:(double)tolerance
                                              status:(nullable OCCTOpStatus *)status;
+ (nullable OCCTShape *)blendedShapeWithPlan:(OCCTBlendPlan *)plan
                                      amount:(double)amount
                                    isFillet:(BOOL)isFillet
                                      status:(nullable OCCTOpStatus *)status
                                     history:(nullable OCCTShapeHistory *)history;

+ (nullable OCCTShellPlan *)prepareShellPlanForShape:(OCCTShape *)shape
                                       atWorldPoints:(NSData *)worldPoints
                                           tolerance:(double)tolerance
                                              status:(nullable OCCTOpStatus *)status;
+ (nullable OCCTShape *)shelledShapeWithPlan:(OCCTShellPlan *)plan
                                   thickness:(double)thickness
                                sharpCorners:(BOOL)sharpCorners
                                      status:(nullable OCCTOpStatus *)status
                                     history:(nullable OCCTShapeHistory *)history;

+ (nullable OCCTOffsetFacePlan *)prepareOffsetFacePlanForShape:(OCCTShape *)shape
                                                 atWorldPoints:(NSData *)worldPoints
                                                     tolerance:(double)tolerance
                                                includeTangent:(BOOL)includeTangent
                                                        status:(nullable OCCTOpStatus *)status;
+ (nullable OCCTShape *)offsetFacesWithPlan:(OCCTOffsetFacePlan *)plan
                                   distance:(double)distance
                            deadlineSeconds:(double)deadlineSeconds
                                     status:(nullable OCCTOpStatus *)status
                                    history:(nullable OCCTShapeHistory *)history;

+ (nullable OCCTReblendPlan *)prepareReblendPlanForShape:(OCCTShape *)shape
                                           atWorldPoints:(NSData *)worldPoints
                                               tolerance:(double)tolerance
                                         deadlineSeconds:(double)deadlineSeconds
                                                  status:(nullable OCCTOpStatus *)status;
+ (nullable OCCTShape *)reblendedShapeWithPlan:(OCCTReblendPlan *)plan
                                        radius:(double)radius
                               deadlineSeconds:(double)deadlineSeconds
                                        status:(nullable OCCTOpStatus *)status;

/// Modifier-op ancestry (step 5): shell and delete-face with the same
/// fill-only `history` the boolean carries — untouched faces report `same`,
/// offset/healed faces `modified`, new faces `generated` — so these ops
/// stop erasing every name downstream. The closed-hollow shell branch
/// reports survival only (its inner faces stay honestly unnamed).
+ (nullable OCCTShape *)shelledShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                           thickness:(double)thickness
                           tolerance:(double)tolerance
                        sharpCorners:(BOOL)sharpCorners
                              status:(nullable OCCTOpStatus *)status
                             history:(nullable OCCTShapeHistory *)history;
+ (nullable OCCTShape *)defeaturedShape:(OCCTShape *)shape
                          atWorldPoints:(NSData *)worldPoints
                              tolerance:(double)tolerance
                                 status:(nullable OCCTOpStatus *)status
                                history:(nullable OCCTShapeHistory *)history;

/// Imprint Edge (spec §4.17): split the faces of `shape` along the curves in
/// `segments` — `extrudedShapeWithOuterLoop:`'s segment records, plane-local
/// to `basis`, but any set of curves, connected or not — so a region of a
/// face becomes a face of its own that push/pull and Offset Face can move.
/// Only curves lying IN a face divide it. Nil with `noTargetMatched` when no
/// face was divided. `history` reports which input face each piece came from.
+ (nullable OCCTShape *)imprintedShape:(OCCTShape *)shape
                              segments:(NSData *)segments
                                 basis:(OCCTPlaneBasis *)basis
                             tolerance:(double)tolerance
                                status:(nullable OCCTOpStatus *)status
                               history:(nullable OCCTShapeHistory *)history;

/// Per-kernel-face geometry, straight from the shape: packed doubles, 10
/// per face — `index, kindCode, normal xyz, centroid xyz, area, extra` —
/// in 1-based indexed-map order. `kindCode`: 0 planar (`extra` = plane
/// offset n·centroid), 1 cylindrical (`normal` = axis direction, `extra` =
/// radius), 2 other (`extra` = 0). Face-orientation is honoured, so a
/// planar normal points OUT of the solid. This is the identity source for
/// bodies whose RENDER is not the kernel tessellation (revolve/sweep/loft
/// assign their brep) — the mesh-table channel votes garbage against a
/// different tessellation, and /v1/faces served duplicate indices for a
/// revolved washer exactly that way (measured 2026-09-01).
+ (nullable NSData *)faceInfoOfShape:(OCCTShape *)shape;

/// The plane's intersection with the shape (`BRepAlgoAPI_Section`), as
/// packed doubles: per section edge `count, x1 y1 z1, … xN yN zN` in the
/// edge's own direction — a line as its two ends, any other curve sampled
/// at `deflection` (chord error, mm). `plane` is six doubles: origin then
/// normal. Pieces arrive unordered; chaining them into loops is the
/// caller's job (`SectionKit`). Nil on a null shape or a failed cut.
+ (nullable NSData *)sectionOfShape:(OCCTShape *)shape
                              plane:(NSData *)plane
                         deflection:(double)deflection;

/// Every edge with exactly two distinct adjacent faces, as packed int32
/// triples `(edgeIndex, faceA, faceB)` — 1-based indexed-map numbering
/// shared with the render mesh's face channel and the ancestry rows; the
/// pair is normalized `faceA < faceB`. Seams and border edges are omitted
/// on purpose: they carry no pair identity, and they are exactly the edges
/// the blend pre-qualifier vetoes anyway.
+ (nullable NSData *)edgeFaceAdjacencyOfShape:(OCCTShape *)shape;

/// The 1-based index of the edge nearest the world point (within
/// `tolerance`), 0 when none — the mint-time bridge from a picked mesh edge
/// to its kernel edge, using the same matching the point-based blends use.
+ (NSInteger)nearestEdgeIndexOfShape:(OCCTShape *)shape
                            toPointX:(double)x y:(double)y z:(double)z
                           tolerance:(double)tolerance;

/// The 1-based index of the face nearest the point (within `tolerance`), 0
/// when none — a tapped render triangle's kernel face, for Measure.
+ (NSInteger)nearestFaceIndexOfShape:(OCCTShape *)shape
                            toPointX:(double)x y:(double)y z:(double)z
                           tolerance:(double)tolerance;

/// Each edge's point halfway along its curve BY ARC LENGTH, as packed
/// doubles `x y z` per edge in the shared 1-based indexed-map order (entry
/// i−1 is edge i). NaN for an edge with no curve (degenerated) or whose
/// length cannot be computed. Independent of the edge's orientation; for a
/// closed edge (a full circle) it is measured from the curve's own first
/// parameter, so it is fixed by the shape. `/v1/edges` reports it, where a
/// tessellation segment's midpoint used to be whichever came first.
+ (nullable NSData *)edgeMidpointsOfShape:(OCCTShape *)shape;

/// Every edge between two faces as line-list segments (6 floats each), taken
/// from the face triangulation so each one lies on a render-mesh edge, along
/// with `edgeIndices` giving each segment's 1-based edge-map index in parallel.
/// Seams and degenerate edges are left out. With `remesh` (or when the shape has
/// no triangulation) a mesh-free copy is tessellated with these deflections,
/// leaving `shape` untouched. Nil when there are none or on failure.
+ (nullable OCCTEdgeSegments *)edgeSegmentsOfShape:(OCCTShape *)shape
                                    angularDeflection:(double)angularDeflection
                                     linearDeflection:(double)linearDeflection
                                               remesh:(BOOL)remesh;

/// The largest fillet radius the edges near `worldPoints` can actually
/// take, found by bisection over REAL (fully checked) `BRepFilletAPI`
/// builds — so the drag clamp and the commit agree by construction, unlike
/// the mesh heuristic it replaces (docs/FREECAD_PLAYBOOK.md F3). The
/// bracket starts at half the body diagonal, tightened by any cylindrical/
/// spherical neighbour's radius. Costs a handful of fillet builds — compute
/// once per drag, never per tick. 0 when nothing blendable is near the
/// points.
+ (double)maxFilletRadiusForShape:(OCCTShape *)shape
                    atWorldPoints:(NSData *)worldPoints
                        tolerance:(double)tolerance;

/// The same for a symmetric chamfer: the largest setback the edges near
/// `worldPoints` take, by bisection over real `BRepFilletAPI_MakeChamfer`
/// builds. Compute once per drag. 0 when nothing chamferable is near.
+ (double)maxChamferDistanceForShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                           tolerance:(double)tolerance;

/// Exact solid volume (mm³) via `BRepGProp`; 0 on failure. Cheap enough for
/// sanity checks (a shell must REMOVE material) and exact enough for tests to
/// pin against analytically-derived values.
+ (double)volumeOfShape:(OCCTShape *)shape;

/// Measure ▸ what one piece of a shape is, for the Measure tool's rows.
/// `kind` 0 = the whole shape, 1 = face `index`, 2 = edge `index` (1-based
/// indexed-map order, as everywhere else). Packed doubles, 20 per answer:
/// - shape `[0]=0, [1] volume, [2…4] centre of mass`, rest 0.
/// - face `[0]=1, [1] surfaceCode, [2] area, [3…5] centroid, [6…8] p,
///   [9…11] d, [12] r, [13] s, [14…16] a point on the face nearest its
///   centroid`, rest 0. surfaceCode 0 plane (p origin, d
///   outward normal), 1 cylinder (p on axis, d axis, r radius), 2 cone
///   (p apex, d axis, r semi-angle in radians, s reference radius), 3 sphere
///   (p centre, r radius), 4 other.
/// - edge `[0]=2, [1] curveCode, [2] length, [3…5] start, [6…8] end,
///   [9…11] c, [12…14] d, [15] r, [16…18] the middle by arc length`. curveCode 0 line, 1 circle or arc
///   (c centre, d axis, r radius), 2 other.
/// Nil on a null shape or a missing index.
+ (nullable NSData *)measureGeometryOfShape:(OCCTShape *)shape
                                       kind:(NSInteger)kind
                                      index:(NSInteger)index
    NS_SWIFT_NAME(measureGeometry(of:kind:index:));

/// Measure ▸ Minimum distance between two pieces (`kind`/`index` as above)
/// of two shapes in the same frame (`BRepExtrema_DistShapeShape`): packed
/// doubles `distance, pointA xyz, pointB xyz`. Nil when it cannot be found.
+ (nullable NSData *)minimumDistanceBetweenShape:(OCCTShape *)a
                                            kind:(NSInteger)kindA
                                           index:(NSInteger)indexA
                                        andShape:(OCCTShape *)b
                                            kind:(NSInteger)kindB
                                           index:(NSInteger)indexB
    NS_SWIFT_NAME(minimumDistance(between:kind:index:and:kind:index:));

/// Tight axis-aligned bounds of the exact geometry (`BRepBndLib::AddOptimal`
/// without triangulation or tolerance padding), in the shape's own frame.
/// `outMin`/`outMax` take three doubles each. NO when the shape is null or
/// empty. The render mesh is an inscribed tessellation, so its box reads a
/// chord error short of a curved part; this one does not.
+ (BOOL)boundsOfShape:(OCCTShape *)shape min:(double *)outMin max:(double *)outMax;

/// The largest tolerance any sub-shape of `shape` carries
/// (`ShapeAnalysis_ShapeTolerance`). Healthy analytic solids sit at
/// `Precision::Confusion()` (1e-7); a shape that has been through healing can
/// carry more, and pick tolerances should scale with THIS, not with the
/// body's bounding box (docs/FREECAD_PLAYBOOK.md T1).
+ (double)maxToleranceOfShape:(OCCTShape *)shape;

// MARK: - STEP interchange (spec §12.1 / §12.2)

/// Write `shapes` to a STEP AP214 file at `path`. Exports EXACT B-rep geometry
/// (analytic surfaces survive), unlike the mesh formats. NO on failure.
+ (BOOL)writeSTEPShapes:(NSArray<OCCTShape *> *)shapes toPath:(NSString *)path;

/// The same file with each shape as a named, coloured product (#133):
/// `names[i]` is shape i's name (empty: none), `colors[i]` its colour as
/// red, green, blue and opacity in 0…1 (an empty array: none). Written
/// through OCCT's XDE document, so the geometry is exactly what
/// `writeSTEPShapes:toPath:` writes. NO on failure.
+ (BOOL)writeSTEPShapes:(NSArray<OCCTShape *> *)shapes
                  names:(NSArray<NSString *> *)names
                 colors:(NSArray<NSArray<NSNumber *> *> *)colors
                 toPath:(NSString *)path;

/// The same again with faces in their own colours: `faceColors[i]` holds
/// five numbers per painted face of shape i, the face's 1-based index in
/// `TopExp::MapShapes(shape, TopAbs_FACE)` (the numbering of
/// `OCCTRenderMesh.faceIndices`) and then red, green, blue and opacity.
/// A face not listed shows the shape's colour. NO on failure.
+ (BOOL)writeSTEPShapes:(NSArray<OCCTShape *> *)shapes
                  names:(NSArray<NSString *> *)names
                 colors:(NSArray<NSArray<NSNumber *> *> *)colors
             faceColors:(NSArray<NSArray<NSNumber *> *> *)faceColors
                 toPath:(NSString *)path;

/// Read every solid from the STEP file at `path`. Empty array on failure — the
/// caller reports an unreadable/unsupported file rather than crashing.
+ (NSArray<OCCTShape *> *)readSTEPFromPath:(NSString *)path;

// MARK: - IGES interchange (File ▸ Export to ▸ IGES, Import)

/// Write `shapes` to an IGES 5.3 file at `path`, solids as B-rep (MSBO), in
/// millimetres. NO on failure.
+ (BOOL)writeIGESShapes:(NSArray<OCCTShape *> *)shapes toPath:(NSString *)path NS_SWIFT_NAME(writeIGES(_:toPath:));

/// Read the solids from the IGES file at `path`. IGES often carries trimmed
/// SURFACES rather than solids: those are sewn and closed into solids where
/// they form closed shells. Healed and validated like STEP; empty on failure.
+ (NSArray<OCCTShape *> *)readIGESFromPath:(NSString *)path NS_SWIFT_NAME(readIGES(fromPath:));

/// `readSTEPFromPath:` / `readIGESFromPath:` reporting what was found into
/// `stats` (each an NSNumber): `solids` the file declared, `sewnSolids`
/// closed from loose faces, `openShells` kept as sheet bodies, `freeFaces`
/// seen outside any solid, and `dropped` shapes that would not heal. Loose
/// faces are sewn at 1e-3 mm.
+ (NSArray<OCCTShape *> *)readSTEPFromPath:(NSString *)path
                                     stats:(NSMutableDictionary<NSString *, NSNumber *> * _Nullable)stats;
+ (NSArray<OCCTShape *> *)readIGESFromPath:(NSString *)path
                                     stats:(NSMutableDictionary<NSString *, NSNumber *> * _Nullable)stats NS_SWIFT_NAME(readIGES(fromPath:stats:));

/// `readSTEPFromPath:stats:` that also reads what the file says each solid
/// is called and how it is coloured (#133): one `OCCTImportedPart` is
/// appended to `parts` for every shape returned, in the same order. A shape
/// stitched together from loose faces gets an empty one.
+ (NSArray<OCCTShape *> *)readSTEPFromPath:(NSString *)path
                                     stats:(NSMutableDictionary<NSString *, NSNumber *> * _Nullable)stats
                                     parts:(NSMutableArray<OCCTImportedPart *> *)parts;

/// How many solids `shape` holds — 0 for a sheet body (an open shell kept
/// at import) whose "volume" would otherwise be a meaningless integral.
+ (NSInteger)solidCountOfShape:(OCCTShape *)shape;

// MARK: - Geometry health + capture replay (docs/FREECAD_PLAYBOOK.md D1/D2)

/// Deep validity report over a shape — the "Check Geometry" pipeline every
/// mature OCCT consumer grows, re-derived from the OCCT documentation with
/// FreeCAD's checker as the worked example. Always cheap context first
/// (sub-shape counts, volume, min/avg/max tolerance, free boundary wires),
/// then `BRepCheck_Analyzer`: when the shape is INVALID, every sub-shape's
/// named statuses are collected — both the status a shape carries in itself
/// and the status it carries IN ITS PARENT (a wire can be fine alone and
/// self-intersecting in its face; OCCT stores those separately). Sub-shapes
/// are named `Face3`/`Edge17` — 1-based indices into the root's indexed map
/// of that type, the convention CAD checkers report in.
///
/// `runBOPCheck` additionally runs `BOPAlgo_ArgumentAnalyzer` (self-
/// intersection, small edges, continuity…) — only when the shape passed
/// `BRepCheck_Analyzer` (its findings are advisory and it is SLOW; FreeCAD
/// gates it the same way), under the kernel deadline so a pathological shape
/// can't hang the caller. Keys: `valid`, `findings` (subshape/type/status/
/// context?), `bopCheckRan`, `bopFindings`, `counts`, `tolerance`,
/// `volumeMM3`, `openFreeWires`, `closedFreeWires` — all JSON-safe.
+ (NSDictionary<NSString *, id> *)healthReportForShape:(OCCTShape *)shape
                                           runBOPCheck:(BOOL)runBOPCheck;

/// Raw deserialization for DIAGNOSTIC REPLAY ONLY. `shapeFromSerialized:`
/// heals-and-validates because stored blobs are a trust boundary — but a
/// capture replay must hand the op EXACTLY the bytes the failing op saw, or
/// it reproduces a different bug. Keeps only the guards that stop the suite
/// dying (read deadline, finite-bounds NaN gate); skips heal-and-validate.
+ (nullable OCCTShape *)rawShapeFromSerialized:(NSData *)data;

#if DEBUG
/// A deterministically INVALID solid — a box whose shell is missing one face
/// (`BRepCheck_NotClosed`) — so tests can exercise the health-report findings
/// path. No public op can build an invalid shape (they all validate), which
/// is exactly why this factory exists. DEBUG only.
+ (nullable OCCTShape *)debugInvalidOpenBoxWithSize:(double)size;

/// Benchmark support (docs/KERNEL_SPEED_PLAN.md step 3): wall-clock ms spent
/// in each phase of `booleanOfShape:`, summed over every call since the last
/// reset. Keys: validateInputs, build, extract, copyUnify, validateResult,
/// history.
+ (NSDictionary<NSString *, NSNumber *> *)debugBooleanPhaseTimings;
+ (void)debugResetBooleanPhaseTimings;
/// Number of input-operand `M3DIsValid` checks performed since the last
/// `debugResetBooleanPhaseTimings`. DEBUG only.
@property (class, nonatomic, readonly) NSInteger debugBooleanInputValidationCount;
/// Turns off the boolean's fallback to its unmerged result (on by default),
/// so a test can reach the path behind it: the loosened-heal refusal. DEBUG
/// only.
+ (void)debugSetBooleanUnmergedFallbackEnabled:(BOOL)enabled;
/// Switch the boolean builder's parallel mode (`SetRunParallel` ships auto-ON
/// at >= 24 total input faces; OFF below) / oriented-bounding-box filtering
/// (ships OFF), for side-by-side comparison. DEBUG only.
+ (void)debugSetBooleanRunParallel:(BOOL)enabled;
+ (void)debugResetBooleanRunParallelToAuto;
+ (void)debugSetBooleanUseOBB:(BOOL)enabled;
/// Toggle known-valid operand caching in `booleanOfShape:` (on by default),
/// for side-by-side comparison. DEBUG only.
+ (void)debugSetBooleanValidCacheEnabled:(BOOL)enabled;
/// Per-face mesh cache counters for the most recent tessellation (any
/// thread), and a way to empty the cache. DEBUG only.
@property (class, nonatomic, readonly) NSInteger debugFaceMeshCacheLastHits;
@property (class, nonatomic, readonly) NSInteger debugFaceMeshCacheLastMisses;
+ (void)debugClearFaceMeshCache;
/// Faces whose triangulation the calling thread's most recent tessellation
/// built or rebuilt; -1 when it returned before meshing. DEBUG only.
@property (class, nonatomic, readonly) NSInteger debugLastTessellatedFaceCount;
/// Runs the post-op heal pass (`ShapeFix_Shape`, then dropping the shape's
/// triangulations) on `shape` in place, whether or not it is valid. DEBUG only.
+ (nullable OCCTShape *)debugHealedShape:(OCCTShape *)shape;
/// Number of `nearestEdgeIndexOfShape:` calls performed since the last
/// `debugResetNearestEdgeIndexCallCount`. DEBUG only.
@property (class, nonatomic, readonly) NSInteger debugNearestEdgeIndexCallCount;
+ (void)debugResetNearestEdgeIndexCallCount;
/// Toggle the `BRepFeat_MakePrism` fast path in `offsetFacesOfShape:` (on by default),
/// for side-by-side comparison against `BRepOffset`. DEBUG only.
+ (void)debugSetOffsetLocalPrismEnabled:(BOOL)enabled;
/// Count of `offsetFacesOfShape:` calls that succeeded via the `BRepFeat_MakePrism`
/// fast path since the last `debugResetOffsetLocalPrismHitCount`. DEBUG only.
@property (class, nonatomic, readonly) NSInteger debugOffsetLocalPrismHitCount;
+ (void)debugResetOffsetLocalPrismHitCount;
/// Total unique faces and faces carrying a non-null `Poly_Triangulation`
/// on `shape` (without running `BRepMesh_IncrementalMesh`). DEBUG only.
+ (NSInteger)debugTotalFaceCountOfShape:(OCCTShape *)shape;
+ (NSInteger)debugTriangulatedFaceCountOfShape:(OCCTShape *)shape;
+ (NSString *)debugMeasureTessellationBreakdownOfShape:(OCCTShape *)shape
                                      linearDeflection:(double)linearDeflection
                                     angularDeflection:(double)angularDeflection;
/// Toggle `GeomAbs_Intersection` with `complete = false` before `complete = true`
/// in `offsetFacesOfShape:` (on by default), for side-by-side comparison. DEBUG only.
+ (void)debugSetOffsetPreferLocalIntersection:(BOOL)enabled;
/// Toggle skipping post-op `BRepCheck_Analyzer` / `ShapeFix` inside
/// `runWithPreviewValidationSkipped:` (on by default). DEBUG only.
+ (void)debugSetSkipPreviewValidation:(BOOL)enabled;
/// Number of `M3DIsValid` calls executed since the last reset. DEBUG only.
@property (class, nonatomic, readonly) NSInteger debugValidationCallCount;
+ (void)debugResetValidationCallCount;
/// Per-drag cache build counters (`boundsBuilds`, `volumeBuilds`,
/// `edgeFacesBuilds`, `dragPlanBuilds`). DEBUG only.
+ (NSDictionary<NSString *, NSNumber *> *)debugDragCacheStats;
+ (void)debugResetDragCacheStats;
#endif

/// Serialize a solid to OCCT's BRep text format, so the analytic geometry can be
/// stored in the document and survive a reload. Nil on failure.
+ (nullable NSData *)serializedShape:(OCCTShape *)shape;

/// Rebuild a solid from `serializedShape:` output. Nil on failure (including a
/// blob written by a different/incompatible OCCT version — callers fall back to
/// the persisted render mesh).
+ (nullable OCCTShape *)shapeFromSerialized:(NSData *)data;

/// Tessellate a world-space shape into a smooth-normalled render mesh (world
/// coordinates). Same deflection semantics as the cylinder method.
+ (OCCTRenderMesh *)renderMeshFromShape:(OCCTShape *)shape
                       angularDeflection:(double)angularDeflection
                        linearDeflection:(double)linearDeflection;

#if DEBUG
/// The same with a deadline of the test's choosing.
+ (OCCTRenderMesh *)renderMeshFromShape:(OCCTShape *)shape
                       angularDeflection:(double)angularDeflection
                        linearDeflection:(double)linearDeflection
                         deadlineSeconds:(double)deadlineSeconds;
#endif

/// A loft's solid straight from its wall surfaces (OCCTBridge+Loft.mm).
/// `walls`: one packed surface each — doubles `uDegree, vDegree, uBreakCount,
/// vKnotCount, uPoleCount, vPoleCount`, the u breaks, the full v knot vector,
/// then `vPoleCount · uPoleCount` homogeneous poles `x·w y·w z·w w`, v-major.
/// `caps`: one packed planar cap each — `nx ny nz ox oy oz loopCount`, then
/// per loop `curveCount` and per curve `degree breakCount breaks…
/// poleCount poles…` (homogeneous). The first loop is the outer.
/// `faceIndices` receives, per wall then per cap, the 1-based index of the
/// face it became in the result (0 when lost). Nil when the faces do not
/// close into a solid.
+ (nullable OCCTShape *)loftShapeWithWalls:(NSArray<NSData *> *)walls
                                      caps:(NSArray<NSData *> *)caps
                                 tolerance:(double)tolerance
                               faceIndices:(NSData * _Nullable * _Nullable)faceIndices;

/// A planar face's boundary for a loft section: doubles `nx ny nz ox oy oz
/// xx xy xz` (outward normal, a point on it, an in-plane axis), `wireCount`
/// (outer wire first), then per wire `edgeCount` and per edge: `kind`
/// (0 line, 1 arc, 2 whole circle, 3 other curve), `pointCount` points
/// along it in wire order (line 2, arc start/mid/end, circle centre then a
/// rim point then radius as x, other: samples), for kind 3 the exact curve
/// (a span count, then per span its degree and `x y z weight` poles; 0 when
/// there is none), then `sampleCount` samples
/// of `point tangent neighbourNormal` (the neighbouring face's normal there,
/// zero where there is none). Nil when the face is not planar.
+ (nullable NSData *)loftFaceBoundaryOfShape:(OCCTShape *)shape
                                   faceIndex:(NSInteger)faceIndex;

@end

NS_ASSUME_NONNULL_END
