#import "OCCTBridgeInternal.h"


#if DEBUG
std::atomic<int64_t> gM3DDebugBoundsBuilds{0};
std::atomic<int64_t> gM3DDebugVolumeBuilds{0};
std::atomic<int64_t> gM3DDebugEdgeFacesBuilds{0};
std::atomic<int64_t> gM3DDebugDragPlanBuilds{0};
#endif

@implementation OCCTShape
- (instancetype)init {
    if ((self = [super init])) {
        _knownValid.store(false, std::memory_order_relaxed);
        _cache = std::make_unique<M3DShapeCache>();
    }
    return self;
}
@end

@implementation OCCTCancelToken
- (instancetype)init {
    if ((self = [super init])) {
        _flag = std::make_shared<std::atomic<bool>>(false);
    }
    return self;
}
- (void)cancel {
    _flag->store(true, std::memory_order_relaxed);
}
- (BOOL)isCancelled {
    return _flag->load(std::memory_order_relaxed) ? YES : NO;
}
@end

// Bound by `runWithCancelToken:block:`; `M3DDeadlineProgress` snapshots it in
// its constructor so parallel OCCT worker threads only touch the copied handle.
thread_local std::shared_ptr<std::atomic<bool>> gM3DThreadCancelFlag;


struct M3DCancelTokenScope {
    std::shared_ptr<std::atomic<bool>> prior;
    explicit M3DCancelTokenScope(std::shared_ptr<std::atomic<bool>> flag)
        : prior(std::move(gM3DThreadCancelFlag)) {
        gM3DThreadCancelFlag = std::move(flag);
    }
    ~M3DCancelTokenScope() {
        gM3DThreadCancelFlag = std::move(prior);
    }
    M3DCancelTokenScope(const M3DCancelTokenScope &) = delete;
    M3DCancelTokenScope &operator=(const M3DCancelTokenScope &) = delete;
};

@implementation OCCTImportedPart
- (instancetype)init {
    if ((self = [super init])) {
        _name = @"";
        _color = @[];
        _faces = [NSData data];
    }
    return self;
}
- (NSString *)name { return _name; }
- (NSArray<NSNumber *> *)color { return _color; }
- (NSData *)faces { return _faces; }
@end

@implementation OCCTPlaneBasis
- (instancetype)initWithOriginX:(double)ox originY:(double)oy originZ:(double)oz
                         xAxisX:(double)xx xAxisY:(double)xy xAxisZ:(double)xz
                         yAxisX:(double)yx yAxisY:(double)yy yAxisZ:(double)yz
                        normalX:(double)nx normalY:(double)ny normalZ:(double)nz {
    if ((self = [super init])) {
        _o[0]=ox; _o[1]=oy; _o[2]=oz;
        _x[0]=xx; _x[1]=xy; _x[2]=xz;
        _y[0]=yx; _y[1]=yy; _y[2]=yz;
        _n[0]=nx; _n[1]=ny; _n[2]=nz;
    }
    return self;
}
@end

@implementation OCCTOpStatus
@end

@implementation OCCTShapeHistory
- (instancetype)init {
    if ((self = [super init])) {
        _rows = [NSData data];
    }
    return self;
}
@end

// Fill a caller-supplied status object (nil status = caller doesn't care).
static void M3DSetStatus(OCCTOpStatus *status, OCCTOpCode code, NSString *detail) {
    if (status == nil) return;
    status.code = code;
    status.detail = detail;
}

// MARK: - Crash guard
//
// OCCT has a few hardware faults left in it: ChFi3d's corner solver
// dereferences an empty extrema result on a clevis
// (an R2 fillet on the concave arcs where a lug cylinder meets the plate's
// side faces) and took the whole app, and the unsaved document, with it
// (2026-09-04). A C++ catch cannot see a SIGSEGV, so the builder calls that
// do real work run inside OCCT's own conversion: OSD::SetSignal installs
// handlers that turn the fault into a longjmp to the nearest
// OCC_CATCH_SIGNALS, which rethrows it as a Standard_Failure — from a normal
// context, with every Standard_ErrorHandler on the way unlinked while the
// stack is still intact (a home-made sigsetjmp guard left them dangling and
// the NEXT kernel call died in Standard_ErrorHandler::FindHandler). OCCT's
// own try blocks up the stack may swallow it (a faulty contour), else the
// catch in M3D_GUARDED reports it typed. The previous signal actions are
// restored on the way out, so a fault anywhere else still crashes the way
// it always did.
struct M3DSignalScope {
    static constexpr int signals[] = {SIGHUP, SIGINT, SIGQUIT, SIGILL, SIGTRAP, SIGABRT,
                                      SIGFPE, SIGBUS, SIGSEGV, SIGSYS, SIGPIPE, SIGTERM};
    static constexpr int count = sizeof(signals) / sizeof(signals[0]);
    static std::mutex &mutex() {
        static std::mutex m;
        return m;
    }
    static int &depth() {
        static int d = 0;
        return d;
    }
    static struct sigaction *saved() {
        static struct sigaction s[count];
        return s;
    }
    M3DSignalScope() {
        std::lock_guard<std::mutex> lock(mutex());
        if (depth()++ == 0) {
            for (int i = 0; i < count; i++) sigaction(signals[i], nullptr, &saved()[i]);
            OSD::SetSignal(OSD_SignalMode_Set, Standard_False);
        }
    }
    ~M3DSignalScope() {
        {
            std::lock_guard<std::mutex> lock(mutex());
            if (--depth() == 0) {
                for (int i = 0; i < count; i++) sigaction(signals[i], &saved()[i], nullptr);
            }
        }
        // The jump out of the handler may have left the faulting signal
        // blocked on this thread; a blocked synchronous signal is fatal.
        sigset_t set;
        sigemptyset(&set);
        for (int i = 0; i < count; i++) sigaddset(&set, signals[i]);
        pthread_sigmask(SIG_UNBLOCK, &set, nullptr);
    }
};

static NSString *M3DCrashMessage(const char *what, const char *detail) {
    NSString *reason = detail ? [NSString stringWithUTF8String:detail] : @"";
    if ([reason rangeOfString:@"SIG"].location != NSNotFound) {
        return [NSString stringWithFormat:
                @"%s: the kernel faulted computing this (%@) and the operation was "
                @"abandoned — the body is unchanged; try a smaller size or fewer edges",
                what, reason];
    }
    return [NSString stringWithFormat:@"%s: %@", what, reason.length ? reason : @"kernel error"];
}

// Run one kernel builder call under the guard. Any Standard_Failure that
// escapes — a converted signal, or a plain OCCT exception the algorithm
// did not handle itself — becomes a typed refusal and returns nil.
#define M3D_GUARDED(statusObj, what, ...) \
    do { \
        M3DSignalScope _signalScope; \
        try { \
            OCC_CATCH_SIGNALS \
            __VA_ARGS__; \
        } catch (Standard_Failure &_failure) { \
            M3DSetStatus(statusObj, OCCTOpCodeKernelRefused, \
                          M3DCrashMessage(what, _failure.GetMessageString())); \
            return nil; \
        } \
    } while (0)

// Every OCCT boolean takes its options from here; DEBUG setters flip them for
// side-by-side comparison (KERNEL_SPEED_PLAN.md step 3 & KERNEL_SPEED_PLAN_2.md
// step 8). Measured on physical iPad (`Daniel Clays`, iOS 27.2.1):
// - OBB gives no gain on small (4.86 vs 4.32 ms) or tilted (100.02 vs 99.15 ms)
//   booleans, so `SetUseOBB` stays OFF.
// - `SetRunParallel` adds ~0.8-1.8 ms overhead on small booleans (4.32 -> 5.16 ms),
//   but speeds up larger/tilted booleans ~2.1x (99.15 -> 47.27 ms solo;
//   107.05 -> 50.64 ms under background preview load). Auto-enables at >= 24
//   total input faces.
static constexpr int kM3DBooleanParallelFaceThreshold = 24;
#if DEBUG
// -1 = auto threshold, 0 = force OFF, 1 = force ON.
std::atomic<int> gM3DBooleanParallelMode{-1};
std::atomic<bool> gM3DBooleanOBB{false};
#endif

static int M3DCountFacesUpTo(const TopTools_ListOfShape &shapes, int limit) {
    int count = 0;
    for (TopTools_ListIteratorOfListOfShape it(shapes); it.More(); it.Next()) {
        for (TopExp_Explorer ex(it.Value(), TopAbs_FACE); ex.More(); ex.Next()) {
            if (++count >= limit) return count;
        }
    }
    return count;
}

static bool M3DShouldRunBooleanParallel(BRepAlgoAPI_BooleanOperation &op) {
#if DEBUG
    const int mode = gM3DBooleanParallelMode.load(std::memory_order_relaxed);
    if (mode >= 0) return mode != 0;
#endif
    int total = M3DCountFacesUpTo(op.Arguments(), kM3DBooleanParallelFaceThreshold);
    if (total >= kM3DBooleanParallelFaceThreshold) return true;
    total += M3DCountFacesUpTo(op.Tools(), kM3DBooleanParallelFaceThreshold - total);
    return total >= kM3DBooleanParallelFaceThreshold;
}

static void M3DConfigureBoolean(BRepAlgoAPI_BooleanOperation &op) {
    op.SetRunParallel(M3DShouldRunBooleanParallel(op) ? Standard_True : Standard_False);
#if DEBUG
    op.SetUseOBB(gM3DBooleanOBB.load(std::memory_order_relaxed) ? Standard_True : Standard_False);
#else
    op.SetUseOBB(Standard_False);
#endif
}

// Configures and builds `op` on argument `a` and tool `b`.
static void M3DBuildBoolean(BRepAlgoAPI_BooleanOperation &op,
                             const TopoDS_Shape &a, const TopoDS_Shape &b) {
    TopTools_ListOfShape args, tools;
    args.Append(a);
    tools.Append(b);
    op.SetArguments(args);
    op.SetTools(tools);
    op.SetNonDestructive(Standard_True);
    M3DConfigureBoolean(op);
    op.Build();
}

// True when the shape has a bounding box with only finite coordinates. A
// shape carrying NaN/inf can parse cleanly and then spin forever inside
// BRepMesh_IncrementalMesh (an infinite loop no catch(...) reaches) — see the
// note in TessellateShape. Also the cheap first gate at every constructive-op
// entry, so degenerate operands are refused instead of propagated.
bool M3DFiniteBounds(const TopoDS_Shape &shape) {
    if (shape.IsNull()) return false;
    Bnd_Box bounds;
    BRepBndLib::Add(shape, bounds);
    if (bounds.IsVoid()) return false;
    Standard_Real xmin, ymin, zmin, xmax, ymax, zmax;
    bounds.Get(xmin, ymin, zmin, xmax, ymax, zmax);
    for (Standard_Real v : {xmin, ymin, zmin, xmax, ymax, zmax}) {
        if (!std::isfinite(v)) return false;
    }
    return true;
}

bool M3DHasTriangulation(const TopoDS_Shape &shape) {
    for (TopExp_Explorer ex(shape, TopAbs_FACE); ex.More(); ex.Next()) {
        TopLoc_Location location;
        if (!BRep_Tool::Triangulation(TopoDS::Face(ex.Current()), location).IsNull()) {
            return true;
        }
    }
    return false;
}

// The same shape without its triangulation: new TShapes sharing the original
// curves and surfaces (so it is cheap), with no face triangulations and no
// edge polygons on them. Null when the copy fails.
TopoDS_Shape M3DWithoutMesh(const TopoDS_Shape &shape) {
    BRepBuilderAPI_Copy copy(shape, /*copyGeom*/ Standard_False, /*copyMesh*/ Standard_False);
    return copy.IsDone() ? copy.Shape() : TopoDS_Shape();
}

// Copy modifier that creates fresh TShapes sharing existing face/edge
// triangulations/polygons by handle, so isolated copies never mutate the
// source shape while untouched faces keep their mesh and need no re-meshing.
// Geometry is shared by default (untouched faces then also hit
// M3DFaceMeshCache); `copyGeom` copies it for a fully private copy whose
// surfaces and curves may be edited in place (deepCopiedShape), recording
// (tri, oldSurf -> newSurf) pairs so M3DFaceMeshCache aliases the copied
// faces onto the source's packed buffers without re-evaluating normals.
struct M3DCopiedSurfaceAlias {
    Handle(Poly_Triangulation) tri;
    Handle(Geom_Surface) oldSurf;
    Handle(Geom_Surface) newSurf;
};

class M3DShareMeshCopyModification : public BRepTools_CopyModification {
public:
    explicit M3DShareMeshCopyModification(bool copyGeom = false)
        : BRepTools_CopyModification(/*theCopyGeom=*/copyGeom ? Standard_True : Standard_False,
                                     /*theCopyMesh=*/Standard_False),
          myCopyGeom(copyGeom) {}

    const std::vector<M3DCopiedSurfaceAlias> &copiedSurfaces() const { return myCopiedSurfaces; }

    bool NewSurface(const TopoDS_Face &theFace,
                    Handle(Geom_Surface) &theSurf,
                    TopLoc_Location &theLoc,
                    double &theTol,
                    bool &theRevWires,
                    bool &theRevFace) override {
        Handle(Poly_Triangulation) oldTri;
        Handle(Geom_Surface) oldSurf;
        if (myCopyGeom) {
            TopLoc_Location triLoc, surfLoc;
            oldTri = BRep_Tool::Triangulation(theFace, triLoc);
            if (!oldTri.IsNull()) {
                oldSurf = BRep_Tool::Surface(theFace, surfLoc);
            }
        }
        if (!BRepTools_CopyModification::NewSurface(theFace, theSurf, theLoc, theTol, theRevWires, theRevFace)) {
            return false;
        }
        if (myCopyGeom && !oldTri.IsNull() && !oldSurf.IsNull() && !theSurf.IsNull() && oldSurf != theSurf) {
            myCopiedSurfaces.push_back({oldTri, oldSurf, theSurf});
        }
        return true;
    }

    Standard_Boolean NewTriangulation(const TopoDS_Face &theFace,
                                      Handle(Poly_Triangulation) &theTri) Standard_OVERRIDE {
        TopLoc_Location loc;
        const Handle(Poly_Triangulation) &tri = BRep_Tool::Triangulation(theFace, loc);
        if (tri.IsNull()) return Standard_False;
        theTri = tri;
        return Standard_True;
    }

    Standard_Boolean NewPolygon(const TopoDS_Edge &theEdge,
                                Handle(Poly_Polygon3D) &thePoly) Standard_OVERRIDE {
        TopLoc_Location loc;
        const Handle(Poly_Polygon3D) &poly = BRep_Tool::Polygon3D(theEdge, loc);
        if (poly.IsNull()) return Standard_False;
        thePoly = poly;
        return Standard_True;
    }

    Standard_Boolean NewPolygonOnTriangulation(const TopoDS_Edge &theEdge,
                                               const TopoDS_Face &theFace,
                                               Handle(Poly_PolygonOnTriangulation) &thePoly) Standard_OVERRIDE {
        TopLoc_Location faceLoc;
        const Handle(Poly_Triangulation) &tri = BRep_Tool::Triangulation(theFace, faceLoc);
        if (tri.IsNull()) return Standard_False;
        const Handle(Poly_PolygonOnTriangulation) &poly =
            BRep_Tool::PolygonOnTriangulation(theEdge, tri, faceLoc);
        if (poly.IsNull()) return Standard_False;
        thePoly = poly;
        return Standard_True;
    }

private:
    bool myCopyGeom = false;
    std::vector<M3DCopiedSurfaceAlias> myCopiedSurfaces;
};

// Whether a shape's GEOMETRY is valid. BRepCheck_Analyzer also checks the
// triangulation a shape carries (each edge's polygon on a face triangulation
// must lie on the edge's 3D curve within its tolerance), and here that
// triangulation is not model data: it is the render cache TessellateShape's
// BRepMesh_IncrementalMesh writes into every adopted body. The mesher can
// write one the analyzer rejects. A pocket whose R1 fillets meet a boss
// tangentially came out exact (188.986 mm³ removed, the hand figure) and
// valid, until its render mesh made Edge21 `invalidPolygonOnTriangulation`;
// then /v1/check called the body invalid and every later boolean refused it
// as "the target solid is invalid" (a reported bug,
// 2026-09-16). So when the shape as stored fails and carries a mesh, judge a
// copy without it. Documents are written without triangulation, so a
// reloaded body never had this problem.
#if DEBUG
std::atomic<bool> gM3DSkipPreviewValidation{true};
std::atomic<int64_t> gM3DValidationCallCount{0};
#endif
static thread_local bool gM3DThreadSkipValidation = false;

static inline bool M3DShouldSkipValidation() {
#if DEBUG
    return gM3DThreadSkipValidation && gM3DSkipPreviewValidation.load(std::memory_order_relaxed);
#else
    return gM3DThreadSkipValidation;
#endif
}

// A caller that asks for history gets a validated result: history rows
// describe the shape returned here, and a commit-time heal or unmerged
// fallback in `ensureValidShape:status:` would return a different one.
struct M3DValidateForHistoryScope {
    bool prior;
    explicit M3DValidateForHistoryScope(bool hasHistory) : prior(gM3DThreadSkipValidation) {
        if (hasHistory) gM3DThreadSkipValidation = false;
    }
    ~M3DValidateForHistoryScope() {
        gM3DThreadSkipValidation = prior;
    }
};

struct M3DSkipValidationScope {
    bool prior;
    M3DSkipValidationScope() : prior(gM3DThreadSkipValidation) {
        gM3DThreadSkipValidation = true;
    }
    ~M3DSkipValidationScope() {
        gM3DThreadSkipValidation = prior;
    }
    M3DSkipValidationScope(const M3DSkipValidationScope &) = delete;
    M3DSkipValidationScope &operator=(const M3DSkipValidationScope &) = delete;
};

bool M3DIsValid(const TopoDS_Shape &shape) {
#if DEBUG
    gM3DValidationCallCount.fetch_add(1, std::memory_order_relaxed);
#endif
    if (BRepCheck_Analyzer(shape).IsValid()) return true;
    if (!M3DHasTriangulation(shape)) return false;
    const TopoDS_Shape bare = M3DWithoutMesh(shape);
    return !bare.IsNull() && BRepCheck_Analyzer(bare).IsValid();
}

// Post-op contract (docs/FREECAD_PLAYBOOK.md I2): a builder's IsDone() is not
// a statement about the RESULT, so check it with BRepCheck_Analyzer; on
// failure make exactly one healing attempt (ShapeFix_Shape) and re-check.
// Returns a null shape when the result is still invalid — the caller must
// fail rather than store it, because a stored invalid solid becomes the
// body's source of truth and is persisted.
// One ShapeFix_Shape pass. ShapeFix edits edges, pcurves and tolerances in
// place, and the result may carry triangulations shared by handle with a
// preview deep copy (M3DShareMeshCopyModification): a face that keeps its
// TShape keeps its old mesh, which may no longer match the fixed geometry.
// BRepMesh keeps any triangulation within the requested deflection, so it
// would not notice. Healing is rare: drop every triangulation and polygon in
// place (the same TShapes, so history rows still describe the result) and let
// the next tessellation mesh the healed shape from scratch.
TopoDS_Shape M3DHeal(const TopoDS_Shape &shape) {
    Handle(ShapeFix_Shape) fixer = new ShapeFix_Shape(shape);
    fixer->Perform();
    const TopoDS_Shape healed = fixer->Shape();
    if (!healed.IsNull()) BRepTools::Clean(healed);
    return healed;
}

TopoDS_Shape M3DHealAndValidate(const TopoDS_Shape &result) {
    if (result.IsNull()) return result;
    if (M3DIsValid(result)) return result;
    const TopoDS_Shape healed = M3DHeal(result);
    if (!healed.IsNull() && M3DIsValid(healed)) return healed;
    return TopoDS_Shape();
}

// Wrap a shape that has ALREADY passed M3DIsValid / M3DHealAndValidate so
// downstream booleans can skip re-running BRepCheck_Analyzer on it.
OCCTShape *M3DWrapValidShape(const TopoDS_Shape &shape) {
    OCCTShape *out = [OCCTShape new];
    out->_shape = shape;
    out->_knownValid.store(M3DFiniteBounds(shape), std::memory_order_relaxed);
    return out;
}

// Wrap a preview shape whose `BRepCheck_Analyzer` pass was skipped; leaves
// `_knownValid` false so `ensureValidShape:status:` validates before commit.
static inline OCCTShape *M3DWrapUncheckedShape(const TopoDS_Shape &shape,
                                               const TopoDS_Shape &unmergedFallback = TopoDS_Shape()) {
    OCCTShape *out = [OCCTShape new];
    out->_shape = shape;
    if (!unmergedFallback.IsNull() && !unmergedFallback.IsSame(shape)) {
        out->_unmergedFallback = unmergedFallback;
    }
    return out;
}

// Record an unchecked result's inputs for the commit-time tolerance baseline.
static inline OCCTShape *M3DNoteToleranceInputs(OCCTShape *out,
                                                std::initializer_list<const TopoDS_Shape *> inputs,
                                                const std::vector<TopoDS_Shape> *more = nullptr) {
    if (out == nil || out->_knownValid.load(std::memory_order_relaxed)) return out;
    for (const TopoDS_Shape *s : inputs) {
        if (s != nullptr && !s->IsNull()) out->_toleranceInputs.push_back(*s);
    }
    if (more != nullptr) {
        for (const TopoDS_Shape &s : *more) {
            if (!s.IsNull()) out->_toleranceInputs.push_back(s);
        }
    }
    return out;
}

static double M3DMaxTolerance(const TopoDS_Shape &shape) {
    ShapeAnalysis_ShapeTolerance analysis;
    return analysis.Tolerance(shape, 1);   // mode > 0: the largest any sub-shape carries
}

// Refuse a healed shape whose tolerance blew up past `max(0.01 * diag, 10 * before)`:
// ShapeFix can "repair" a broken pcurve by loosening tolerance to part size,
// which makes downstream booleans silently no-op.
static bool M3DHealedToleranceTooLoose(const TopoDS_Shape &healed,
                                       double preHealTolerance,
                                       double &outHealedTolerance) {
    Bnd_Box bounds;
    BRepBndLib::Add(healed, bounds);
    const double limit = std::max(1e-2 * sqrt(bounds.SquareExtent()),
                                  10.0 * preHealTolerance);
    outHealedTolerance = M3DMaxTolerance(healed);
    return outHealedTolerance > limit;
}

static void M3DSetTooLooseToleranceStatus(OCCTOpStatus *status, double healedTolerance) {
    M3DSetStatus(status, OCCTOpCodeInvalidResult,
                 [NSString stringWithFormat:
                  @"the result could only be repaired by loosening its tolerance to "
                  @"%.3g mm, too loose to build on (faces meeting tangentially or "
                  @"coinciding)", healedTolerance]);
}

// Unwrap the single solid from an op result. OCCT booleans hand back a
// COMPOUND even when it holds exactly one solid; storing the compound feeds
// downstream ops (shell, fillet) input they are not specified for. Returns
// the solid itself when there is exactly one, otherwise a null shape with
// `solidCount` saying whether that was 0 (empty result) or several.
static TopoDS_Shape M3DExtractSingleSolid(const TopoDS_Shape &shape,
                                           int &solidCount) {
    solidCount = 0;
    TopoDS_Shape single;
    for (TopExp_Explorer ex(shape, TopAbs_SOLID); ex.More(); ex.Next()) {
        ++solidCount;
        if (solidCount == 1) single = ex.Current();
    }
    return solidCount == 1 ? single : TopoDS_Shape();
}

// Exact volume via BRepGProp; 0 on any failure. Shared by the public
// volumeOfShape: and the shell sanity check.
//
// The ADAPTIVE overload, integrating per knot span to a relative precision.
// The default fixed-order Gauss rule is exact for planar and analytic faces
// but not across a B-spline's knot spans: a spline-walled extrude read 0.4–
// 1.3% high depending only on how the same curve was parameterised (found by
// the spline-profile pin, 2026-09-02). With Eps + IsUseSpan the B-rep volume
// matches the closed-form area × height to 1e-6.
double M3DVolume(const TopoDS_Shape &shape) {
    if (shape.IsNull()) return 0.0;
    try {
        GProp_GProps props;
        BRepGProp::VolumePropertiesGK(shape, props, /*Eps*/ 1e-7,
                                      /*OnlyClosed*/ Standard_False,
                                      /*IsUseSpan*/ Standard_True);
        return props.Mass();
    } catch (...) {
        return 0.0;
    }
}

static bool M3DCachedFiniteBounds(OCCTShape *shape) {
    if (shape == nil || shape->_shape.IsNull()) return false;
    M3DShapeCache *cache = shape->_cache.get();
    if (cache == nullptr) return M3DFiniteBounds(shape->_shape);
    std::call_once(cache->finiteBoundsOnce, [&] {
        cache->finiteBounds = M3DFiniteBounds(shape->_shape);
    });
    return cache->finiteBounds;
}

static bool M3DCachedBounds(OCCTShape *shape, double *outMin, double *outMax) {
    if (shape == nil || shape->_shape.IsNull()) return false;
    M3DShapeCache *cache = shape->_cache.get();
    if (cache == nullptr) return false;
    std::call_once(cache->boundsOnce, [&] {
#if DEBUG
        gM3DDebugBoundsBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        try {
            Bnd_Box box;
            BRepBndLib::AddOptimal(shape->_shape, box, Standard_False, Standard_False);
            if (box.IsVoid()) return;
            double mn[3], mx[3];
            box.Get(mn[0], mn[1], mn[2], mx[0], mx[1], mx[2]);
            for (int i = 0; i < 3; ++i) {
                if (!std::isfinite(mn[i]) || !std::isfinite(mx[i])) return;
            }
            for (int i = 0; i < 3; ++i) {
                cache->boundsMin[i] = mn[i];
                cache->boundsMax[i] = mx[i];
            }
            cache->hasBounds = true;
        } catch (...) {
            cache->hasBounds = false;
        }
    });
    if (!cache->hasBounds) return false;
    if (outMin != nullptr) {
        for (int i = 0; i < 3; ++i) outMin[i] = cache->boundsMin[i];
    }
    if (outMax != nullptr) {
        for (int i = 0; i < 3; ++i) outMax[i] = cache->boundsMax[i];
    }
    return true;
}

static const TopoDS_Shape &M3DCachedSingleSolid(OCCTShape *shape, int &solidCount) {
    M3DShapeCache *cache = shape->_cache.get();
    std::call_once(cache->singleSolidOnce, [&] {
        cache->singleSolid = M3DExtractSingleSolid(shape->_shape, cache->solidCount);
    });
    solidCount = cache->solidCount;
    return cache->singleSolid;
}

static const TopoDS_Shape &M3DCachedInputSolid(OCCTShape *shape) {
    int solidCount = 0;
    const TopoDS_Shape &single = M3DCachedSingleSolid(shape, solidCount);
    return single.IsNull() ? shape->_shape : single;
}

static double M3DCachedVolume(OCCTShape *shape) {
    if (shape == nil || shape->_shape.IsNull()) return 0.0;
    M3DShapeCache *cache = shape->_cache.get();
    if (cache == nullptr) return M3DVolume(shape->_shape);
    std::call_once(cache->volumeOnce, [&] {
#if DEBUG
        gM3DDebugVolumeBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        cache->volume = M3DVolume(shape->_shape);
    });
    return cache->volume;
}

static double M3DCachedSingleSolidVolume(OCCTShape *shape) {
    const TopoDS_Shape &input = M3DCachedInputSolid(shape);
    if (input.IsSame(shape->_shape)) {
        return M3DCachedVolume(shape);
    }
    M3DShapeCache *cache = shape->_cache.get();
    std::call_once(cache->singleSolidVolumeOnce, [&] {
#if DEBUG
        gM3DDebugVolumeBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        cache->singleSolidVolume = M3DVolume(input);
    });
    return cache->singleSolidVolume;
}

static const TopTools_IndexedMapOfShape &M3DCachedFaceMap(OCCTShape *shape) {
    M3DShapeCache *cache = shape->_cache.get();
    std::call_once(cache->faceMapOnce, [&] {
        TopExp::MapShapes(M3DCachedInputSolid(shape), TopAbs_FACE, cache->faceMap);
    });
    return cache->faceMap;
}

static const TopTools_IndexedMapOfShape &M3DCachedEdgeMap(OCCTShape *shape) {
    M3DShapeCache *cache = shape->_cache.get();
    std::call_once(cache->edgeMapOnce, [&] {
        TopExp::MapShapes(shape->_shape, TopAbs_EDGE, cache->edgeMap);
    });
    return cache->edgeMap;
}

static const TopTools_IndexedDataMapOfShapeListOfShape &M3DCachedEdgeFaces(OCCTShape *shape) {
    M3DShapeCache *cache = shape->_cache.get();
    std::call_once(cache->edgeFacesOnce, [&] {
#if DEBUG
        gM3DDebugEdgeFacesBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        TopExp::MapShapesAndAncestors(shape->_shape, TopAbs_EDGE, TopAbs_FACE, cache->edgeFaces);
    });
    return cache->edgeFaces;
}

static const TopTools_IndexedDataMapOfShapeListOfShape &M3DCachedInputEdgeFaces(OCCTShape *shape) {
    const TopoDS_Shape &input = M3DCachedInputSolid(shape);
    if (input.IsSame(shape->_shape)) {
        return M3DCachedEdgeFaces(shape);
    }
    M3DShapeCache *cache = shape->_cache.get();
    std::call_once(cache->inputEdgeFacesOnce, [&] {
#if DEBUG
        gM3DDebugEdgeFacesBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        TopExp::MapShapesAndAncestors(input, TopAbs_EDGE, TopAbs_FACE, cache->inputEdgeFaces);
    });
    return cache->inputEdgeFaces;
}

// A progress indicator whose only job is to abort a runaway kernel loop: the
// NaN fuzzing rounds proved BRepMesh_IncrementalMesh (and BRepTools::Read)
// Generous against real work (normal tessellation is milliseconds), tight
// against a hang the user would otherwise force-quit out of.

// Deadline for CONSTRUCTIVE builders (boolean/fillet/chamfer/defeaturing).
// Separate from the mesher/read deadline because a legitimately huge model's
// boolean deserves more rope than a tessellation — but not infinite rope:
// a tangent union in a filleted cover model was found spinning the MainActor
// FOREVER at 99% CPU (health kept answering — it runs off the listener queue
// — which is exactly the wedge H1 exists to prevent). A hang also never
// returns, so it evades failure capture entirely; a deadline turns it into a
// typed, captured, reproducible failure.

// Same-domain unification, shared by unifiedShape: and the boolean result
// path. (unifyEdges, unifyFaces, concatBSplines) — faces and edges, but do
// NOT merge B-spline geometry: that would change analytic surfaces into
// something else. Returns the input on any failure — the un-unified shape is
// still valid.
static TopoDS_Shape M3DUnified(const TopoDS_Shape &shape,
                                const TopTools_MapOfShape *keep = nullptr) {
    try {
        ShapeUpgrade_UnifySameDomain unifier(
            shape, Standard_True, Standard_True, Standard_False);
        if (keep != nullptr && !keep->IsEmpty()) unifier.KeepShapes(*keep);
        unifier.Build();
        const TopoDS_Shape result = unifier.Shape();
        return result.IsNull() ? shape : result;
    } catch (...) {
        return shape;
    }
}

@interface OCCTRenderMesh () {
@public
    NSInteger _vertexCount;
    NSInteger _triangleCount;
    NSData *_positions;
    NSData *_normals;
    NSData *_indices;
    NSData *_faceIndices;
    NSData *_faceRanges;
}
@end

static OCCTRenderMesh *EmptyRenderMesh() {
    OCCTRenderMesh *out = [OCCTRenderMesh new];
    out->_vertexCount = 0;
    out->_triangleCount = 0;
    out->_positions = [NSData data];
    out->_normals = [NSData data];
    out->_indices = [NSData data];
    out->_faceIndices = [NSData data];
    out->_faceRanges = [NSData data];
    return out;
}

// Tessellate a shape and extract SMOOTH per-vertex normals from each face's
// analytic surface. Shared by the cylinder and general-shape render paths.
//
// Exception barrier: BRepMesh_IncrementalMesh and BRepAdaptor_Surface::D1
// raise Standard_Failure (a C++ exception) on degenerate or corrupt shapes —
// e.g. a marginal boolean result or a blob from another OCCT version.
// Letting one unwind through the Obj-C++ frame into Swift is a hard crash,
// and this runs on the main success path (adoptBRep tessellates every OCCT
// result). An empty mesh reads as failure upstream: adoptBRep leaves the
// body on the Euclid path.
static const double kM3DMeshMinSizeOfDeflection = 0.3;

// OCCT's torus splitter refines a small round far past the angle asked for:
// four R0.2 rim fillets on a 4 mm block came to 10,112 triangles EACH — 40k
// of the body's 43k — and every push/pull preview re-meshed and re-processed
// all of it (2026-12-04, "it stutters a lot"). Torus faces are meshed first,
// with a minimum triangle size of a third of the chord error (0.03 mm at
// High quality: ~1.3–3.5k triangles for such a fillet, far below what the
// screen can show; a big torus' triangles are larger than that anyway);
// the whole-solid pass then keeps their triangulation and shares their
// edges' division. Only tori: the same MinSize on every face re-spaced
// ordinary cylindrical rounds (a 1° first row along an R2 edge) and the
// mesh-based face picking leaked into them.
void M3DPreMeshTori(const TopoDS_Shape &solid,
                             const IMeshTools_Parameters &base,
                             const Message_ProgressRange &progress) {
    BRep_Builder builder;
    TopoDS_Compound tori;
    builder.MakeCompound(tori);
    int torusCount = 0;
    for (TopExp_Explorer ex(solid, TopAbs_FACE); ex.More(); ex.Next()) {
        const TopoDS_Face face = TopoDS::Face(ex.Current());
        if (BRepAdaptor_Surface(face, Standard_False).GetType() != GeomAbs_Torus) continue;
        TopLoc_Location loc;
        if (!BRep_Tool::Triangulation(face, loc).IsNull()) continue;
        builder.Add(tori, face);
        ++torusCount;
    }
    if (torusCount == 0) return;
    IMeshTools_Parameters params = base;
    params.MinSize = base.Deflection * kM3DMeshMinSizeOfDeflection;
    params.InParallel = torusCount > 1 ? Standard_True : Standard_False;
    try {
        BRepMesh_IncrementalMesh(tori, params, progress);
    } catch (...) {
        // The whole-solid pass meshes it the ordinary way.
    }
}

// Per-face packed render data (docs/KERNEL_SPEED_PLAN.md step 1). A boolean or
// offset result shares the triangulation (either via the same TShape or via
// M3DShareMeshCopyModification) and Geom_Surface of every face it did not
// modify; repacking those faces' nodes and evaluating their surface normals is
// the cost a drag pays for the whole body. Cache the packed buffers per face:
// key (Poly_Triangulation*, Geom_Surface*, Location, SurfLocation, Orientation, deflections)
// lets copied shapes that share triangulation hit the cache while preserving
// byte-for-byte identity (a face re-meshed in place misses, and faces whose
// TFace carries an internal surface location still cache safely). The entry holds
// Handles to the Geom_Surface and Poly_Triangulation so freed addresses are
// never reused while cached. Face IDs are per shape and are never cached. The
// deflection pair is part of the key, so callers with other settings never
// evict the render path's entries. Only the document render path
// (renderMeshFromShape) uses the cache: throwaway shapes (cylinder previews,
// edge-segment remesh copies) have fresh triangulations that could never hit.
// Bounded by face count and by bytes; a memory warning empties it.
namespace {
struct M3DFaceMeshKey {
    const void *triangulation; const void *surface; size_t locHash; size_t surfLocHash;
    int orientation; double lin, ang;
    bool operator==(const M3DFaceMeshKey &o) const {
        return triangulation == o.triangulation && surface == o.surface
            && locHash == o.locHash && surfLocHash == o.surfLocHash
            && orientation == o.orientation
            && lin == o.lin && ang == o.ang;
    }
};
struct M3DFaceMeshKeyHash {
    size_t operator()(const M3DFaceMeshKey &k) const {
        size_t h = std::hash<const void *>()(k.triangulation);
        h ^= std::hash<const void *>()(k.surface) + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2);
        h ^= k.locHash + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2);
        h ^= k.surfLocHash + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2);
        h ^= std::hash<double>()(k.lin) + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2);
        h ^= std::hash<double>()(k.ang) + 0x9e3779b97f4a7c15ULL + (h << 6) + (h >> 2);
        return h * 31 + (size_t)k.orientation;
    }
};
struct M3DFaceMeshPayload {
    std::vector<float> positions, normals;
    std::vector<uint32_t> indices;   // face-local
    uint64_t contentKey = 0;
    size_t heldBytes = 0;   // packed buffers + the triangulation this payload keeps alive
};
struct M3DFaceMeshEntry {
    M3DFaceMeshKey key;
    Handle(Geom_Surface) surface;
    TopLoc_Location location;
    TopLoc_Location surfLocation;
    Handle(Poly_Triangulation) triangulation;
    std::shared_ptr<const M3DFaceMeshPayload> payload;
};
using M3DFaceMeshList = std::list<std::shared_ptr<const M3DFaceMeshEntry>>;
const size_t kM3DFaceMeshCacheCapacity = 4096;
// Buffers + held triangulations; the Geom_Surface an entry keeps alive is
// not counted, so the real footprint is slightly larger.
const size_t kM3DFaceMeshCacheByteBudget = 32u << 20;
size_t gM3DFaceMeshBytes = 0;
std::mutex gM3DFaceMeshMutex;
M3DFaceMeshList gM3DFaceMeshLRU;   // front = most recent
std::unordered_map<M3DFaceMeshKey, M3DFaceMeshList::iterator, M3DFaceMeshKeyHash> gM3DFaceMeshIndex;
std::unordered_map<const void *, std::vector<M3DFaceMeshKey>> gM3DFaceMeshByTri;
std::unordered_map<const M3DFaceMeshPayload *, size_t> gM3DFaceMeshPayloadRefs;
long gM3DFaceMeshLastHits = 0, gM3DFaceMeshLastMisses = 0;
#if DEBUG
// Per thread, so a background preview tessellation never overwrites the
// count a caller reads after its own tessellation.
} // close anon namespace briefly
thread_local long gM3DLastTessellatedFaces = 0;
namespace {
#endif

void M3DFaceMeshClearLocked() {
    gM3DFaceMeshIndex.clear();
    gM3DFaceMeshLRU.clear();
    gM3DFaceMeshByTri.clear();
    gM3DFaceMeshPayloadRefs.clear();
    gM3DFaceMeshBytes = 0;
}

void M3DFaceMeshRetainPayloadBytesLocked(const M3DFaceMeshPayload *payload) {
    if (!payload) return;
    if (++gM3DFaceMeshPayloadRefs[payload] == 1) {
        gM3DFaceMeshBytes += payload->heldBytes;
    }
}

void M3DFaceMeshReleasePayloadBytesLocked(const M3DFaceMeshPayload *payload) {
    if (!payload) return;
    auto it = gM3DFaceMeshPayloadRefs.find(payload);
    if (it == gM3DFaceMeshPayloadRefs.end()) return;
    if (--it->second == 0) {
        gM3DFaceMeshBytes -= payload->heldBytes;
        gM3DFaceMeshPayloadRefs.erase(it);
    }
}

uint64_t M3DHashFaceGeometry(const float *pos, const float *norm, size_t floatCount,
                             const uint32_t *idx, uint32_t indexBase, size_t indexCount) {
    uint64_t h = 0xcbf29ce484222325ULL;
    auto mixWord = [&](uint32_t w) {
        h ^= (uint64_t)w;
        h *= 0x100000001b3ULL;
    };
    auto mixFloat = [&](float f) {
        uint32_t bits = 0;
        std::memcpy(&bits, &f, sizeof(uint32_t));
        if (bits == 0x80000000u) bits = 0;   // canonicalize -0.0f
        mixWord(bits);
    };
    mixWord((uint32_t)floatCount);
    mixWord((uint32_t)indexCount);
    for (size_t i = 0; i < floatCount; ++i) mixFloat(pos[i]);
    for (size_t i = 0; i < floatCount; ++i) mixFloat(norm[i]);
    for (size_t i = 0; i < indexCount; ++i) mixWord(idx[i] - indexBase);
    h ^= h >> 33;
    h *= 0xff51afd7ed558ccdULL;
    h ^= h >> 33;
    h *= 0xc4ceb9fe1a85ec53ULL;
    h ^= h >> 33;
    return h;
}

void M3DFaceMeshRemoveFromByTriLocked(const M3DFaceMeshKey &key) {
    auto it = gM3DFaceMeshByTri.find(key.triangulation);
    if (it == gM3DFaceMeshByTri.end()) return;
    auto &vec = it->second;
    vec.erase(std::remove(vec.begin(), vec.end(), key), vec.end());
    if (vec.empty()) gM3DFaceMeshByTri.erase(it);
}

std::shared_ptr<const M3DFaceMeshEntry> M3DFaceMeshLookup(
        const M3DFaceMeshKey &key, const TopLoc_Location &loc,
        const TopLoc_Location &surfLoc,
        const Handle(Poly_Triangulation) &tri,
        const Handle(Geom_Surface) &surf) {
    std::lock_guard<std::mutex> lock(gM3DFaceMeshMutex);
    auto it = gM3DFaceMeshIndex.find(key);
    if (it == gM3DFaceMeshIndex.end()) return nullptr;
    const auto &entry = *it->second;
    if (entry->triangulation != tri || entry->surface != surf
        || !entry->location.IsEqual(loc) || !entry->surfLocation.IsEqual(surfLoc)) {
        return nullptr;
    }
    gM3DFaceMeshLRU.splice(gM3DFaceMeshLRU.begin(), gM3DFaceMeshLRU, it->second);
    return entry;
}

void M3DFaceMeshInsertLocked(std::shared_ptr<const M3DFaceMeshEntry> entry) {
    M3DFaceMeshRetainPayloadBytesLocked(entry->payload.get());
    auto it = gM3DFaceMeshIndex.find(entry->key);
    const bool existed = (it != gM3DFaceMeshIndex.end());
    if (existed) {
        const auto oldPayload = (*it->second)->payload;
        gM3DFaceMeshLRU.erase(it->second);
        gM3DFaceMeshIndex.erase(it);
        M3DFaceMeshReleasePayloadBytesLocked(oldPayload.get());
    }
    gM3DFaceMeshLRU.push_front(entry);
    gM3DFaceMeshIndex[entry->key] = gM3DFaceMeshLRU.begin();
    if (!existed) {
        gM3DFaceMeshByTri[entry->key.triangulation].push_back(entry->key);
    }
    while (gM3DFaceMeshLRU.size() > kM3DFaceMeshCacheCapacity
           || (gM3DFaceMeshBytes > kM3DFaceMeshCacheByteBudget && gM3DFaceMeshLRU.size() > 1)) {
        const M3DFaceMeshKey evictedKey = gM3DFaceMeshLRU.back()->key;
        const auto evictedPayload = gM3DFaceMeshLRU.back()->payload;
        gM3DFaceMeshIndex.erase(evictedKey);
        gM3DFaceMeshLRU.pop_back();
        M3DFaceMeshRemoveFromByTriLocked(evictedKey);
        M3DFaceMeshReleasePayloadBytesLocked(evictedPayload.get());
    }
}

void M3DFaceMeshInsert(std::shared_ptr<const M3DFaceMeshEntry> entry) {
    std::lock_guard<std::mutex> lock(gM3DFaceMeshMutex);
    M3DFaceMeshInsertLocked(std::move(entry));
}

void M3DFaceMeshAliasCopiedSurfaces(const std::vector<M3DCopiedSurfaceAlias> &aliases) {
    if (aliases.empty()) return;
    std::lock_guard<std::mutex> lock(gM3DFaceMeshMutex);
    for (const auto &alias : aliases) {
        auto triIt = gM3DFaceMeshByTri.find(alias.tri.get());
        if (triIt == gM3DFaceMeshByTri.end()) continue;
        const std::vector<M3DFaceMeshKey> keys = triIt->second;
        for (const auto &oldKey : keys) {
            auto idxIt = gM3DFaceMeshIndex.find(oldKey);
            if (idxIt == gM3DFaceMeshIndex.end()) continue;
            const auto &oldEntry = *idxIt->second;
            if (oldEntry->triangulation != alias.tri || oldEntry->surface != alias.oldSurf) continue;
            M3DFaceMeshKey newKey = oldEntry->key;
            newKey.surface = alias.newSurf.get();
            if (gM3DFaceMeshIndex.find(newKey) != gM3DFaceMeshIndex.end()) continue;
            auto newEntry = std::make_shared<M3DFaceMeshEntry>();
            newEntry->key = newKey;
            newEntry->surface = alias.newSurf;
            newEntry->location = oldEntry->location;
            newEntry->surfLocation = oldEntry->surfLocation;
            newEntry->triangulation = oldEntry->triangulation;
            newEntry->payload = oldEntry->payload;
            M3DFaceMeshInsertLocked(std::move(newEntry));
        }
    }
}
// Empty the cache under memory pressure (every Apple platform, native macOS
// included). Registered once, on the first cached tessellation.
void M3DFaceMeshWatchMemory() {
    static std::once_flag once;
    std::call_once(once, [] {
        static dispatch_source_t source = dispatch_source_create(
            DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
            DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_event_handler(source, ^{
            std::lock_guard<std::mutex> lock(gM3DFaceMeshMutex);
            M3DFaceMeshClearLocked();
        });
        dispatch_resume(source);
    });
}
} // namespace

OCCTRenderMesh *TessellateShape(const TopoDS_Shape &solid,
                                       double linearDeflection,
                                       double angularDeflection,
                                       bool useCache,
                                       double deadlineSeconds) {
#if DEBUG
  gM3DLastTessellatedFaces = -1;   // stays -1 when this call returns early
#endif
  try {
    // Refuse non-finite geometry BEFORE meshing. A shape carrying NaN/inf
    // coordinates can parse cleanly (correct face counts and all) and then
    // spin forever inside BRepMesh_IncrementalMesh — an INFINITE LOOP, which
    // the catch(...) below cannot catch, on the MainActor, i.e. an
    // unrecoverable freeze on document open. Verified by fuzzing the BREP
    // reader (2026-08-25 review round 3). Also protects the internal path
    // when a degenerate kernel op emits a NaN.
    if (!M3DFiniteBounds(solid)) return EmptyRenderMesh();

    // The finite-bounds gate above catches NaN COORDINATES; the deadline
    // catches everything else that makes the mesher spin (degenerate
    // pcurves, self-intersecting tolerance zones from a fuzzed blob). A
    // tripped deadline yields an empty mesh — the same recoverable failure
    // as any other bad shape — instead of a frozen MainActor. (The simple
    // constructor auto-Performs with no progress hook, so parameters go
    // through IMeshTools_Parameters.)
    M3DDeadlineProgress *deadline = new M3DDeadlineProgress(deadlineSeconds);
    Handle(Message_ProgressIndicator) progress(deadline);
    IMeshTools_Parameters params;
    params.Deflection = linearDeflection;
    params.Angle = angularDeflection;
    params.Relative = Standard_False;
    params.InParallel = Standard_True;
    // Faces the mesher (re)built: a triangulation handle that differs after
    // meshing, whether the face had none or had one too coarse to keep.
    std::vector<Handle(Poly_Triangulation)> trianglesBefore;   // held, so no address reuse
    for (TopExp_Explorer fx(solid, TopAbs_FACE); fx.More(); fx.Next()) {
        TopLoc_Location l0;
        trianglesBefore.push_back(BRep_Tool::Triangulation(TopoDS::Face(fx.Current()), l0));
    }
    // An interrupted pass leaves half-meshed faces on the shape, and a coarser
    // retry would keep them as fine enough: holes on screen. Drop them.
    auto dropUnfinished = [&] {
        BRep_Builder builder;
        TopoDS_Compound unfinished;
        builder.MakeCompound(unfinished);
        size_t i = 0;
        for (TopExp_Explorer fx(solid, TopAbs_FACE); fx.More(); fx.Next(), ++i) {
            TopLoc_Location l0;
            if (BRep_Tool::Triangulation(TopoDS::Face(fx.Current()), l0) != trianglesBefore[i]) {
                builder.Add(unfinished, fx.Current());
            }
        }
        BRepTools::Clean(unfinished);
    };
    M3DPreMeshTori(solid, params, progress->Start());
    if (deadline->Fired()) { dropUnfinished(); return EmptyRenderMesh(); }
    BRepMesh_IncrementalMesh mesher(solid, params, progress->Start());
    if (deadline->Fired()) { dropUnfinished(); return EmptyRenderMesh(); }
#if DEBUG
    {
        long remeshed = 0;
        size_t i = 0;
        for (TopExp_Explorer fx(solid, TopAbs_FACE); fx.More(); fx.Next(), ++i) {
            TopLoc_Location l0;
            if (BRep_Tool::Triangulation(TopoDS::Face(fx.Current()), l0) != trianglesBefore[i]) ++remeshed;
        }
        gM3DLastTessellatedFaces = remeshed;
    }
#endif

    std::vector<float> positions, normals;
    std::vector<uint32_t> indices;
    std::vector<uint32_t> faceIndices;
    std::vector<OCCTFaceMeshRange> faceRanges;

    // The SAME numbering the health report and (coming) element naming use:
    // 1-based index into the shape's indexed face map. The explorer below
    // usually walks in map order, but "usually" is not a contract — look each
    // face up instead of trusting the walk.
    TopTools_IndexedMapOfShape faceMap;
    TopExp::MapShapes(solid, TopAbs_FACE, faceMap);
    long hits = 0, misses = 0;
    if (useCache) M3DFaceMeshWatchMemory();
    std::vector<std::shared_ptr<const M3DFaceMeshEntry>> newEntries;

    for (TopExp_Explorer ex(solid, TopAbs_FACE); ex.More(); ex.Next()) {
        TopoDS_Face face = TopoDS::Face(ex.Current());
        const uint32_t faceIndex = (uint32_t)faceMap.FindIndex(face);
        TopLoc_Location loc;
        Handle(Poly_Triangulation) tri = BRep_Tool::Triangulation(face, loc);
        if (tri.IsNull()) continue;
        TopLoc_Location surfLoc;
        Handle(Geom_Surface) surf = BRep_Tool::Surface(face, surfLoc);
        const bool cacheEligible = useCache && !surf.IsNull();

        const uint32_t base = (uint32_t)(positions.size() / 3);
        const size_t i0 = indices.size();
        const M3DFaceMeshKey key{tri.get(), surf.get(), loc.HashCode(), surfLoc.HashCode(),
                                  (int)face.Orientation(), linearDeflection, angularDeflection};
        if (auto hit = cacheEligible ? M3DFaceMeshLookup(key, loc, surfLoc, tri, surf) : nullptr) {
            ++hits;
            positions.insert(positions.end(), hit->payload->positions.begin(), hit->payload->positions.end());
            normals.insert(normals.end(), hit->payload->normals.begin(), hit->payload->normals.end());
            for (uint32_t i : hit->payload->indices) indices.push_back(base + i);
            faceIndices.insert(faceIndices.end(), hit->payload->indices.size() / 3, faceIndex);
            faceRanges.push_back(OCCTFaceMeshRange{
                faceIndex,
                base,
                (uint32_t)(positions.size() / 3) - base,
                (uint32_t)i0,
                (uint32_t)(indices.size() - i0),
                0,
                hit->payload->contentKey
            });
            continue;
        }
        if (useCache) ++misses;
        const size_t p0 = positions.size();

        const gp_Trsf trsf = loc.Transformation();
        const bool reversed = (face.Orientation() == TopAbs_REVERSED);
        const bool haveUV = tri->HasUVNodes();
        BRepAdaptor_Surface surfAdaptor(face, Standard_False);

        for (Standard_Integer i = 1; i <= tri->NbNodes(); ++i) {
            gp_Pnt p = tri->Node(i).Transformed(trsf);
            positions.push_back((float)p.X());
            positions.push_back((float)p.Y());
            positions.push_back((float)p.Z());

            gp_Vec n(0.0, 0.0, 1.0);
            if (haveUV) {
                gp_Pnt2d uv = tri->UVNode(i);
                gp_Pnt sp; gp_Vec du, dv;
                surfAdaptor.D1(uv.X(), uv.Y(), sp, du, dv);
                gp_Vec cross = du.Crossed(dv);
                if (cross.Magnitude() > 1e-12) {
                    n = cross.Normalized();
                    if (reversed) n.Reverse();
                    n.Transform(trsf);
                }
            }
            normals.push_back((float)n.X());
            normals.push_back((float)n.Y());
            normals.push_back((float)n.Z());
        }

        for (Standard_Integer t = 1; t <= tri->NbTriangles(); ++t) {
            Standard_Integer a, b, c;
            tri->Triangle(t).Get(a, b, c);
            if (reversed) std::swap(b, c);
            indices.push_back(base + (uint32_t)(a - 1));
            indices.push_back(base + (uint32_t)(b - 1));
            indices.push_back(base + (uint32_t)(c - 1));
            faceIndices.push_back(faceIndex);
        }

        const uint64_t contentKey = M3DHashFaceGeometry(
            positions.data() + p0,
            normals.data() + p0,
            positions.size() - p0,
            indices.data() + i0,
            base,
            indices.size() - i0);
        faceRanges.push_back(OCCTFaceMeshRange{
            faceIndex,
            base,
            (uint32_t)(positions.size() / 3) - base,
            (uint32_t)i0,
            (uint32_t)(indices.size() - i0),
            0,
            contentKey
        });

        if (!cacheEligible) continue;
        auto payload = std::make_shared<M3DFaceMeshPayload>();
        payload->positions.assign(positions.begin() + p0, positions.end());
        payload->normals.assign(normals.begin() + p0, normals.end());
        payload->indices.reserve(indices.size() - i0);
        for (size_t k = i0; k < indices.size(); ++k) payload->indices.push_back(indices[k] - base);
        payload->contentKey = contentKey;
        payload->heldBytes = (payload->positions.size() + payload->normals.size()) * sizeof(float)
            + payload->indices.size() * sizeof(uint32_t)
            + (size_t)tri->NbNodes() * sizeof(gp_Pnt) + (size_t)tri->NbTriangles() * sizeof(Poly_Triangle);

        auto entry = std::make_shared<M3DFaceMeshEntry>();   // inserted after the walk
        entry->key = key;
        entry->surface = surf;
        entry->location = loc;
        entry->surfLocation = surfLoc;
        entry->triangulation = tri;
        entry->payload = std::move(payload);
        newEntries.push_back(std::move(entry));
    }
    // A body bigger than half the budget is not cached: walked in the same
    // order every call, strict LRU would evict each face just before it is
    // needed again, so it would only churn.
    size_t newBytes = 0;
    for (const auto &e : newEntries) newBytes += e->payload->heldBytes;
    if (newBytes <= kM3DFaceMeshCacheByteBudget / 2) {
        for (auto &e : newEntries) M3DFaceMeshInsert(std::move(e));
    }
    if (useCache) {
        std::lock_guard<std::mutex> lock(gM3DFaceMeshMutex);
        gM3DFaceMeshLastHits = hits;
        gM3DFaceMeshLastMisses = misses;
    }

    OCCTRenderMesh *out = [OCCTRenderMesh new];
    out->_vertexCount = (NSInteger)(positions.size() / 3);
    out->_triangleCount = (NSInteger)(indices.size() / 3);
    out->_positions = [NSData dataWithBytes:positions.data() length:positions.size() * sizeof(float)];
    out->_normals = [NSData dataWithBytes:normals.data() length:normals.size() * sizeof(float)];
    out->_indices = [NSData dataWithBytes:indices.data() length:indices.size() * sizeof(uint32_t)];
    out->_faceIndices = [NSData dataWithBytes:faceIndices.data() length:faceIndices.size() * sizeof(uint32_t)];
    out->_faceRanges = [NSData dataWithBytes:faceRanges.data() length:faceRanges.size() * sizeof(OCCTFaceMeshRange)];
    return out;
  } catch (...) {
    return EmptyRenderMesh();
  }
}

@implementation OCCTMeshResult {
@public
    NSInteger _triangleCount;
    NSInteger _vertexCount;
    double _volume;
}
- (NSInteger)triangleCount { return _triangleCount; }
- (NSInteger)vertexCount { return _vertexCount; }
- (double)volume { return _volume; }
@end

@implementation OCCTFaceTypeCounts {
@public
    NSInteger _planar;
    NSInteger _cylindrical;
    NSInteger _other;
}
- (NSInteger)planar { return _planar; }
- (NSInteger)cylindrical { return _cylindrical; }
- (NSInteger)other { return _other; }
@end

@implementation OCCTRenderMesh
- (NSInteger)vertexCount { return _vertexCount; }
- (NSInteger)triangleCount { return _triangleCount; }
- (NSData *)positions { return _positions; }
- (NSData *)normals { return _normals; }
- (NSData *)indices { return _indices; }
- (NSData *)faceIndices { return _faceIndices; }
@end

@implementation OCCTEdgeSegments {
    NSData *_segments;
    NSData *_edgeIndices;
    NSInteger _segmentCount;
}
- (instancetype)initWithSegments:(NSData *)segments
                     edgeIndices:(NSData *)edgeIndices
                    segmentCount:(NSInteger)segmentCount {
    if ((self = [super init])) {
        _segments = segments;
        _edgeIndices = edgeIndices;
        _segmentCount = segmentCount;
    }
    return self;
}
- (NSData *)segments { return _segments; }
- (NSData *)edgeIndices { return _edgeIndices; }
- (NSInteger)segmentCount { return _segmentCount; }
@end

struct M3DRoundGeometry {
    gp_Ax1 axis; double t0 = 0, t1 = 0; gp_Vec nA, nB;
};

struct M3DPreparedReblendSpec {
    Standard_Integer faceIndex = 0;
    int s0 = -1, s1 = -1;
    double oldRadius = 0;
    int convexity = 0;
    bool geomValid = false;
    M3DRoundGeometry geom;
};

@interface OCCTBlendPlan () {
@public
    OCCTShape *_shape;
    std::set<Standard_Integer> _qualified;
}
@end
@implementation OCCTBlendPlan
@end

@interface OCCTShellPlan () {
@public
    OCCTShape *_shape;
    TopoDS_Shape _input;
    TopTools_ListOfShape _openFaces;
}
@end
@implementation OCCTShellPlan
@end

@interface OCCTOffsetFacePlan () {
@public
    OCCTShape *_shape;
    TopoDS_Shape _input;
    std::set<Standard_Integer> _picked;
    TopoDS_Face _pickedFace;
    TopTools_ListOfShape _faces;
    double _beforeVolume;
    double _tolerance;
    BOOL _includeTangent;
}
@end
@implementation OCCTOffsetFacePlan
@end

@interface OCCTReblendPlan () {
@public
    OCCTShape *_shape;
    TopoDS_Shape _sharp;
    std::vector<TopoDS_Edge> _restored;
    std::vector<M3DPreparedReblendSpec> _specs;
    std::vector<long> _restoredOwners;
    bool _allGeomValid;
}
@end
@implementation OCCTReblendPlan
@end

@implementation OCCTBridge

+ (NSString *)occtVersion {
    return @OCC_VERSION_COMPLETE;
}

+ (void)runWithCancelToken:(nullable OCCTCancelToken *)token
                     block:(void (NS_NOESCAPE ^)(void))block {
    if (block == nil) return;
    M3DCancelTokenScope scope(token != nil ? token->_flag : std::shared_ptr<std::atomic<bool>>());
    block();
}

+ (BOOL)isKnownValidShape:(OCCTShape *)shape {
    return shape != nil && shape->_knownValid.load(std::memory_order_relaxed) ? YES : NO;
}

+ (nullable OCCTShape *)ensureValidShape:(OCCTShape *)shape
                                  status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || shape->_shape.IsNull()) return nil;
    if (shape->_knownValid.load(std::memory_order_relaxed)) {
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        return shape;
    }
    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult, @"the solid failed validity checking");
            return nil;
        }
        if (M3DIsValid(shape->_shape)) {
            shape->_knownValid.store(true, std::memory_order_relaxed);
            M3DSetStatus(status, OCCTOpCodeOK, nil);
            return shape;
        }
        // An unchecked boolean preview whose face merge broke a valid result:
        // keep the result unmerged, exactly as `booleanOfShape:` does when it
        // validates (the merge runs before the heal there too).
        if (!shape->_unmergedFallback.IsNull() && M3DIsValid(shape->_unmergedFallback)) {
            M3DSetStatus(status, OCCTOpCodeOK, nil);
            return M3DWrapValidShape(shape->_unmergedFallback);
        }
        // Same baseline as the validated boolean path: the result's own
        // tolerance and its inputs', so a large but legitimate input tolerance
        // is not refused here when the live path would have accepted it.
        double preHealTolerance = M3DMaxTolerance(shape->_shape);
        for (const TopoDS_Shape &input : shape->_toleranceInputs) {
            preHealTolerance = std::max(preHealTolerance, M3DMaxTolerance(input));
        }
        // Heal a copy: ShapeFix edits tolerances and pcurves in place, and
        // this TShape is still shown by the preview body that holds it.
        BRepBuilderAPI_Copy copier(shape->_shape, Standard_True, Standard_False);
        if (!copier.IsDone()) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult, @"the solid failed validity checking");
            return nil;
        }
        Handle(ShapeFix_Shape) fixer = new ShapeFix_Shape(copier.Shape());
        fixer->Perform();
        const TopoDS_Shape healed = fixer->Shape();
        if (!healed.IsNull() && M3DIsValid(healed)) {
            double healedTolerance = 0.0;
            if (M3DHealedToleranceTooLoose(healed, preHealTolerance, healedTolerance)) {
                M3DSetTooLooseToleranceStatus(status, healedTolerance);
                return nil;
            }
            M3DSetStatus(status, OCCTOpCodeOK, nil);
            return M3DWrapValidShape(healed);
        }
        M3DSetStatus(status, OCCTOpCodeInvalidResult, @"the solid failed validity checking");
        return nil;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (void)runWithPreviewValidationSkipped:(void (NS_NOESCAPE ^)(void))block {
    if (block == nil) return;
    M3DSkipValidationScope scope;
    block();
}

+ (OCCTMeshResult *)meshBoxWithSize:(double)size {
    TopoDS_Shape box = BRepPrimAPI_MakeBox(size, size, size).Shape();

    // Tessellate. Linear deflection 0.1 mm is fine for a spike sanity check.
    BRepMesh_IncrementalMesh mesher(box, 0.1);
    mesher.Perform();

    NSInteger tris = 0;
    NSInteger verts = 0;
    for (TopExp_Explorer ex(box, TopAbs_FACE); ex.More(); ex.Next()) {
        TopoDS_Face face = TopoDS::Face(ex.Current());
        TopLoc_Location loc;
        Handle(Poly_Triangulation) tri = BRep_Tool::Triangulation(face, loc);
        if (!tri.IsNull()) {
            tris += tri->NbTriangles();
            verts += tri->NbNodes();
        }
    }

    GProp_GProps props;
    BRepGProp::VolumeProperties(box, props);

    OCCTMeshResult *result = [OCCTMeshResult new];
    result->_triangleCount = tris;
    result->_vertexCount = verts;
    result->_volume = props.Mass();
    return result;
}

+ (OCCTFaceTypeCounts *)extrudeCircleFaceCountsWithRadius:(double)r
                                                   height:(double)height {
    // Circle on the XY plane → planar face → prism along +Z.
    gp_Ax2 axis(gp_Pnt(0.0, 0.0, 0.0), gp_Dir(0.0, 0.0, 1.0));
    gp_Circ circle(axis, r);
    TopoDS_Edge edge = BRepBuilderAPI_MakeEdge(circle);
    TopoDS_Wire wire = BRepBuilderAPI_MakeWire(edge);
    TopoDS_Face face = BRepBuilderAPI_MakeFace(wire);
    TopoDS_Shape solid = BRepPrimAPI_MakePrism(face, gp_Vec(0.0, 0.0, height));

    NSInteger planar = 0, cyl = 0, other = 0;
    for (TopExp_Explorer ex(solid, TopAbs_FACE); ex.More(); ex.Next()) {
        BRepAdaptor_Surface surf(TopoDS::Face(ex.Current()));
        switch (surf.GetType()) {
            case GeomAbs_Plane: planar++; break;
            case GeomAbs_Cylinder: cyl++; break;
            default: other++; break;
        }
    }

    OCCTFaceTypeCounts *counts = [OCCTFaceTypeCounts new];
    counts->_planar = planar;
    counts->_cylindrical = cyl;
    counts->_other = other;
    return counts;
}

+ (OCCTRenderMesh *)cylinderRenderMeshWithCenterX:(double)cx
                                          centerY:(double)cy
                                           radius:(double)r
                                             zMin:(double)zMin
                                             zMax:(double)zMax
                                 angularDeflection:(double)angularDeflection
                                  linearDeflection:(double)linearDeflection {
    const double height = zMax - zMin;
    gp_Ax2 axis(gp_Pnt(cx, cy, zMin), gp_Dir(0.0, 0.0, 1.0));
    TopoDS_Shape solid = BRepPrimAPI_MakeCylinder(axis, r, height).Shape();
    return TessellateShape(solid, linearDeflection, angularDeflection);
}

// MARK: - B-rep source of truth

// Build a wire on the plane z=`z` from packed (x,y) doubles.
static TopoDS_Wire PolyWire(NSData *loop, double z) {
    const double *p = (const double *)loop.bytes;
    NSUInteger n = loop.length / (2 * sizeof(double));
    BRepBuilderAPI_MakePolygon poly;
    for (NSUInteger i = 0; i < n; ++i) poly.Add(gp_Pnt(p[2*i], p[2*i+1], z));
    poly.Close();
    return poly.Wire();
}

// Build a closed wire from one packed conic: `cx, cy, rx, ry, rotation`
// (see OCCTBridge.h). Null wire when `rx` is not positive — the caller then
// falls back to the polyline.
//
// `gp_Elips` REQUIRES its major radius first and refuses major < minor, and
// the sketch's own semi-axes are in no particular order, so the larger one is
// chosen here and the reference direction turned a quarter turn when that is
// the y semi-axis. Equal radii would make `gp_Elips` degenerate, so a circle
// is built as a circle — which is also what keeps a drilled hole reporting as
// a cylindrical face rather than a surface of extrusion.
static TopoDS_Wire ConicWire(const double *c, double z) {
    const double cx = c[0], cy = c[1], rx = c[2], ry = c[3], rot = c[4];
    if (!(rx > 1e-12) || !(ry > 1e-12)) return TopoDS_Wire();
    const gp_Pnt centre(cx, cy, z);
    const gp_Dir up(0.0, 0.0, 1.0);
    if (fabs(rx - ry) <= 1e-9 * fmax(rx, ry)) {
        gp_Ax2 ax(centre, up);
        BRepBuilderAPI_MakeEdge me{gp_Circ(ax, rx)};
        if (!me.IsDone()) return TopoDS_Wire();
        return BRepBuilderAPI_MakeWire(me.Edge()).Wire();
    }
    const bool xIsMajor = rx > ry;
    const double angle = xIsMajor ? rot : rot + M_PI_2;
    gp_Ax2 ax(centre, up, gp_Dir(cos(angle), sin(angle), 0.0));
    BRepBuilderAPI_MakeEdge me{
        gp_Elips(ax, xIsMajor ? rx : ry, xIsMajor ? ry : rx)};
    if (!me.IsDone()) return TopoDS_Wire();
    return BRepBuilderAPI_MakeWire(me.Edge()).Wire();
}

// Build a wire on the plane z=`z` from packed edges: 7 doubles each,
// `isArc, x1, y1, x2, y2, midX, midY` (see OCCTBridge.h).
//
// A tessellated arc reaches OCCT as a polyline and stays one forever after: a
// fillet on the rim then has one segment per facet, and STEP exports every
// one of them as a plane. Three points reconstruct the circle exactly, and
// GC_MakeArcOfCircle takes them in traversal order, so a chain walked
// backwards needs no sign flip anywhere.
//
// Returns a null wire on any bad edge; the caller falls back to the polyline
// rather than building half a boundary.
/// ONE B-spline edge through a sketch spline's control points — the SAME
/// curve the sketch draws (docs/SPLINE_PROFILE_DESIGN.md). Each span of the
/// centripetal Catmull–Rom is exactly a cubic Bézier (the math mirrors
/// `CatmullRomBezier.swift`; the Swift tests pin it against `splinePoints`,
/// the volume tests pin this against the Swift); the spans are joined into
/// a single C1 B-spline so the wall it sweeps is one face, not one per span.
/// Degenerate spans — an OPEN spline's ends, whose neighbours are clamped —
/// are straight, as the sketch draws them. A closed spline's curve returns
/// to its first point and MakeEdge makes it a closed edge.
static bool M3DSplineEdge(const double *xy, NSUInteger count, bool closed,
                           double z, TopoDS_Edge &outEdge) {
    if (count < 2) return false;
    if (count == 2) {
        BRepBuilderAPI_MakeEdge me(gp_Pnt(xy[0], xy[1], z), gp_Pnt(xy[2], xy[3], z));
        if (!me.IsDone()) return false;
        outEdge = me.Edge();
        return true;
    }
    const long n = (long)count;
    const long spans = closed ? n : n - 1;
    auto P = [&](long i) -> gp_Pnt2d {
        long k = closed ? (((i % n) + n) % n) : std::min(std::max(i, 0L), n - 1);
        return gp_Pnt2d(xy[2 * k], xy[2 * k + 1]);
    };
    // A chain of cubic Béziers IS a B-spline by construction: 3·spans + 1
    // poles, knots 0…spans with multiplicities [4, 3, …, 3, 4]. Assembled
    // directly — no concatenation utility, no tolerance, nothing that could
    // reshape a join — so the edge is exactly the Bézier chain.
    TColgp_Array1OfPnt poles(1, (Standard_Integer)(3 * spans + 1));
    for (long s = 0; s < spans; ++s) {
        const gp_Pnt2d p0 = P(s - 1), p1 = P(s), p2 = P(s + 1), p3 = P(s + 2);
        const double t0 = 0.0;
        const double t1 = t0 + std::sqrt(p0.Distance(p1));
        const double t2 = t1 + std::sqrt(p1.Distance(p2));
        const double t3 = t2 + std::sqrt(p2.Distance(p3));
        gp_Pnt2d b1, b2;
        if (!(t1 > t0 && t2 > t1 && t3 > t2)) {
            b1 = gp_Pnt2d(p1.X() + (p2.X() - p1.X()) / 3, p1.Y() + (p2.Y() - p1.Y()) / 3);
            b2 = gp_Pnt2d(p2.X() - (p2.X() - p1.X()) / 3, p2.Y() - (p2.Y() - p1.Y()) / 3);
        } else {
            const double h = t2 - t1;
            const double d1x = ((p1.X() - p0.X()) / (t1 - t0) * (t2 - t1)
                                + (p2.X() - p1.X()) / (t2 - t1) * (t1 - t0)) / (t2 - t0);
            const double d1y = ((p1.Y() - p0.Y()) / (t1 - t0) * (t2 - t1)
                                + (p2.Y() - p1.Y()) / (t2 - t1) * (t1 - t0)) / (t2 - t0);
            const double d2x = ((p2.X() - p1.X()) / (t2 - t1) * (t3 - t2)
                                + (p3.X() - p2.X()) / (t3 - t2) * (t2 - t1)) / (t3 - t1);
            const double d2y = ((p2.Y() - p1.Y()) / (t2 - t1) * (t3 - t2)
                                + (p3.Y() - p2.Y()) / (t3 - t2) * (t2 - t1)) / (t3 - t1);
            b1 = gp_Pnt2d(p1.X() + d1x * h / 3, p1.Y() + d1y * h / 3);
            b2 = gp_Pnt2d(p2.X() - d2x * h / 3, p2.Y() - d2y * h / 3);
        }
        const Standard_Integer base = (Standard_Integer)(3 * s);
        poles.SetValue(base + 1, gp_Pnt(p1.X(), p1.Y(), z));
        poles.SetValue(base + 2, gp_Pnt(b1.X(), b1.Y(), z));
        poles.SetValue(base + 3, gp_Pnt(b2.X(), b2.Y(), z));
        poles.SetValue(base + 4, gp_Pnt(p2.X(), p2.Y(), z));   // == next span's first pole
    }
    // Knots at the CENTRIPETAL parameters the tangents were derived with, so
    // consecutive Béziers meet with EQUAL derivatives — parametric C1 — and
    // each joint's multiplicity can drop from 3 to 2 without moving the
    // curve. Uniform knots left OCCT reading the chain as C0 from its knot
    // structure alone, and BRepOffset refuses C0 (BRepOffset_C0Geometry):
    // a revolved spline could not be shelled at any wall (2026-09-02).
    TColStd_Array1OfReal knots(1, (Standard_Integer)(spans + 1));
    TColStd_Array1OfInteger mults(1, (Standard_Integer)(spans + 1));
    knots.SetValue(1, 0.0);
    mults.SetValue(1, 4);
    double t = 0.0;
    for (long s = 0; s < spans; ++s) {
        double h = std::sqrt(P(s).Distance(P(s + 1)));
        if (!(h > 1e-9)) h = 1e-6;
        t += h;
        knots.SetValue((Standard_Integer)s + 2, t);
        mults.SetValue((Standard_Integer)s + 2, (s == spans - 1) ? 4 : 3);
    }
    Handle(Geom_BSplineCurve) curve;
    try {
        curve = new Geom_BSplineCurve(poles, knots, mults, 3);
    } catch (...) {
        return false;
    }
    if (curve.IsNull()) return false;
    // Lower every interior joint to C1 where the two Béziers agree (they do
    // by construction, except beside a straight end span or a degenerate
    // one); a joint that refuses stays C0 rather than being reshaped — the
    // wire builder then splits the edge there.
    for (Standard_Integer k = curve->NbKnots() - 1; k >= 2; --k) {
        if (curve->Multiplicity(k) > 2) {
            try { curve->RemoveKnot(k, 2, 1.0e-7); } catch (...) {}
        }
    }
    BRepBuilderAPI_MakeEdge me(curve);
    if (!me.IsDone()) return false;
    outEdge = me.Edge();
    return true;
}

/// ONE edge from a spline design's EXACT curve (`ExactSplineCurve`):
/// `spans` cubic Béziers given as 3·spans + 1 poles, joined at knots spaced
/// by `intervals`. The Swift side spaces the knots so every smooth joint is
/// parametric C1, so each interior knot drops to multiplicity 2 without
/// moving the curve. A span starting at a corner (sharp point) has its
/// interval negated: that knot stays C0 and its parameter goes to `corners`,
/// where the wire builder splits the edge — Swift decides the corners, so
/// the wire's edge count is exactly what it expects. A curve with no corner
/// whose poles are all collinear is a LINE edge. A handful of spans, where
/// the entity's dense bake would make one B-spline span per sample (slow to
/// extrude and to fillet).
static bool M3DBezierChainEdge(const double *intervals, const double *xy, NSUInteger spans,
                               double z, TopoDS_Edge &outEdge,
                               std::vector<double> *corners = nullptr) {
    if (spans < 1) return false;
    bool anyCorner = false;
    for (NSUInteger s = 1; s < spans; ++s) anyCorner = anyCorner || intervals[s] < 0;
    const Standard_Integer np = (Standard_Integer)(3 * spans + 1);
    TColgp_Array1OfPnt poles(1, np);
    for (Standard_Integer k = 0; k < np; ++k) {
        poles.SetValue(k + 1, gp_Pnt(xy[2 * k], xy[2 * k + 1], z));
    }
    const gp_Pnt a = poles.Value(1), b = poles.Value(np);
    const double len = a.Distance(b);
    if (len > 1e-9 && !anyCorner) {
        const gp_Dir d(gp_Vec(a, b));
        bool straight = true;
        for (Standard_Integer k = 1; k <= np && straight; ++k) {
            if (gp_Vec(a, poles.Value(k)).CrossMagnitude(gp_Vec(d)) > 1e-9 * std::max(1.0, len)) straight = false;
        }
        if (straight) {
            BRepBuilderAPI_MakeEdge me(a, b);
            if (!me.IsDone()) return false;
            outEdge = me.Edge();
            return true;
        }
    }
    TColStd_Array1OfReal knots(1, (Standard_Integer)(spans + 1));
    TColStd_Array1OfInteger mults(1, (Standard_Integer)(spans + 1));
    knots.SetValue(1, 0.0);
    mults.SetValue(1, 4);
    double t = 0.0;
    std::vector<bool> cornerKnot(spans + 2, false);
    for (NSUInteger s = 0; s < spans; ++s) {
        if (s > 0 && intervals[s] < 0) {
            cornerKnot[s + 1] = true;  // the knot this span starts at
            if (corners) corners->push_back(t);
        }
        t += std::max(std::fabs(intervals[s]), 1e-9);
        knots.SetValue((Standard_Integer)s + 2, t);
        mults.SetValue((Standard_Integer)s + 2, (s == spans - 1) ? 4 : 3);
    }
    Handle(Geom_BSplineCurve) curve;
    try {
        curve = new Geom_BSplineCurve(poles, knots, mults, 3);
    } catch (...) {
        return false;
    }
    if (curve.IsNull()) return false;
    for (Standard_Integer k = curve->NbKnots() - 1; k >= 2; --k) {
        if (!cornerKnot[k] && curve->Multiplicity(k) > 2) {
            try { curve->RemoveKnot(k, 2, 1.0e-7); } catch (...) {}
        }
    }
    BRepBuilderAPI_MakeEdge me(curve);
    if (!me.IsDone()) return false;
    outEdge = me.Edge();
    return true;
}

/// An exact chain's pieces between its corners (the knot parameters
/// `M3DBezierChainEdge` reported) — exactly those, so a smooth joint whose
/// knot would not reduce never adds a piece Swift does not count.
/// (`GeomConvert::C0BSplineToArrayOfC1BSplineCurve` leaves a closed chain
/// whole, so its wall would be one face creased along the corner.)
static Handle(TColGeom_HArray1OfBSplineCurve) M3DSplitAtCorners(const Handle(Geom_BSplineCurve) &bs,
                                                                const std::vector<double> &corners) {
    std::vector<double> cuts{bs->FirstParameter()};
    cuts.insert(cuts.end(), corners.begin(), corners.end());
    cuts.push_back(bs->LastParameter());
    if (cuts.size() < 3) return nullptr;
    Handle(TColGeom_HArray1OfBSplineCurve) pieces =
        new TColGeom_HArray1OfBSplineCurve(1, (Standard_Integer)cuts.size() - 1);
    for (size_t k = 0; k + 1 < cuts.size(); ++k) {
        Handle(Geom_BSplineCurve) piece = Handle(Geom_BSplineCurve)::DownCast(bs->Copy());
        try {
            piece->Segment(cuts[k], cuts[k + 1]);
        } catch (...) {
            return nullptr;
        }
        pieces->SetValue((Standard_Integer)k + 1, piece);
    }
    return pieces;
}

/// Records are walked by KIND (see `packSegments`): a line or arc is 7
/// doubles, a spline is `kind, count, count x,y pairs` and becomes ONE edge.
static TopoDS_Wire SegWire(NSData *segs, double z) {
    const double *p = (const double *)segs.bytes;
    const NSUInteger total = segs.length / sizeof(double);
    BRepBuilderAPI_MakeWire mw;
    NSUInteger i = 0, records = 0;
    bool closedSpline = false;
    while (i < total) {
        const double kind = p[i];
        if (kind < 1.5) {
            if (i + 7 > total) return TopoDS_Wire();
            const double *e = p + i;
            gp_Pnt a(e[1], e[2], z), b(e[3], e[4], z);
            if (a.IsEqual(b, 1e-12)) return TopoDS_Wire();
            bool added = false;
            if (e[0] > 0.5) {
                gp_Pnt m(e[5], e[6], z);
                GC_MakeArcOfCircle mk(a, m, b);
                // Collinear samples have no circle through them; a "flat arc"
                // is a straight line and is built as one rather than failing.
                if (mk.IsDone()) {
                    BRepBuilderAPI_MakeEdge me(mk.Value());
                    if (!me.IsDone()) return TopoDS_Wire();
                    mw.Add(me.Edge());
                    added = true;
                }
            }
            if (!added) {
                BRepBuilderAPI_MakeEdge me(a, b);
                if (!me.IsDone()) return TopoDS_Wire();
                mw.Add(me.Edge());
            }
            i += 7;
        } else {
            if (i + 2 > total) return TopoDS_Wire();
            const NSUInteger count = (NSUInteger)p[i + 1];
            const bool exact = kind > 3.5;
            // An exact record: `spans` intervals, then 3·spans + 1 poles.
            const NSUInteger length = exact ? 2 + count + 2 * (3 * count + 1) : 2 + 2 * count;
            if (i + length > total) return TopoDS_Wire();
            const bool closed = exact ? kind > 4.5 : kind > 2.5;
            TopoDS_Edge edge;
            std::vector<double> corners;
            if (exact) {
                if (!M3DBezierChainEdge(p + i + 2, p + i + 2 + count, count, z, edge, &corners)) return TopoDS_Wire();
            } else if (!M3DSplineEdge(p + i + 2, count, closed, z, edge)) {
                return TopoDS_Wire();
            }
            // A joint the spline could not make C1 (an open spline's straight
            // end span meeting the curve at a corner) becomes an EDGE
            // boundary: a face may not carry a crease inside it — offsets
            // refuse, tangent chains stop there anyway.
            Standard_Real f = 0, l = 0;
            Handle(Geom_Curve) c3d = BRep_Tool::Curve(edge, f, l);
            Handle(Geom_BSplineCurve) bs = Handle(Geom_BSplineCurve)::DownCast(c3d);
            bool split = false;
            if (!bs.IsNull()) {
                Handle(TColGeom_HArray1OfBSplineCurve) pieces;
                if (exact) {
                    pieces = M3DSplitAtCorners(bs, corners);
                } else {
                    try {
                        GeomConvert::C0BSplineToArrayOfC1BSplineCurve(bs, pieces, 1.0e-7);
                    } catch (...) { pieces.Nullify(); }
                }
                if (!pieces.IsNull() && pieces->Length() > 1) {
                    for (Standard_Integer k = pieces->Lower(); k <= pieces->Upper(); ++k) {
                        const Handle(Geom_BSplineCurve) &piece = pieces->Value(k);
                        // A straight piece (an open spline's end span) is a
                        // LINE edge: it extrudes to a plane and revolves to a
                        // cone, and reads as such downstream.
                        bool straight = true;
                        const gp_Pnt a = piece->StartPoint(), b = piece->EndPoint();
                        const double len = a.Distance(b);
                        if (len > 1e-9) {
                            const gp_Dir d(gp_Vec(a, b));
                            for (Standard_Integer q = piece->Poles().Lower(); q <= piece->Poles().Upper() && straight; ++q) {
                                const gp_Vec ap(a, piece->Pole(q));
                                if (ap.CrossMagnitude(gp_Vec(d)) > 1e-7 * std::max(1.0, len)) straight = false;
                            }
                        } else {
                            straight = false;
                        }
                        BRepBuilderAPI_MakeEdge me = straight ? BRepBuilderAPI_MakeEdge(a, b)
                                                              : BRepBuilderAPI_MakeEdge(piece);
                        if (!me.IsDone()) return TopoDS_Wire();
                        mw.Add(me.Edge());
                        ++records;
                    }
                    split = true;
                }
            }
            if (!split) mw.Add(edge);
            if (closed) closedSpline = true;
            i += length;
        }
        ++records;
    }
    // A boundary needs at least two edges — unless it is one closed spline.
    if (records < 2 && !closedSpline) return TopoDS_Wire();
    if (!mw.IsDone()) return TopoDS_Wire();
    return mw.Wire();
}

/// Build the profile FACE that every profile-driven op starts from, on the
/// plane z = `z` in profile-local space.
///
/// Factored out of `extrudedShapeWithOuterLoop:` so revolve, sweep and loft
/// begin from EXACTLY the same wires an extrude does — the analytic conic, the
/// exact arc segments, or the polyline, chosen in that order. Anything less
/// would mean a circle staying round when extruded and going faceted when
/// revolved, which is the sort of quiet inconsistency the B-rep work exists to
/// remove. Returns a null face on any failure.
static TopoDS_Face M3DProfileFace(NSData *outerLoop,
                                   NSData *outerConic,
                                   NSArray<NSData *> *holes,
                                   NSData *holeConics,
                                   NSData *outerSegments,
                                   NSArray<NSData *> *holeSegments,
                                   double z) {
    TopoDS_Wire outerWire;
    if (outerConic != nil && outerConic.length >= 5 * sizeof(double)) {
        outerWire = ConicWire((const double *)outerConic.bytes, z);
    }
    if (outerWire.IsNull() && outerSegments != nil && outerSegments.length > 0) {
        outerWire = SegWire(outerSegments, z);
    }
    if (outerWire.IsNull()) {
        if (outerLoop.length < 3 * 2 * (NSInteger)sizeof(double)) return TopoDS_Face();
        outerWire = PolyWire(outerLoop, z);
    }
    if (outerWire.IsNull()) return TopoDS_Face();

    BRepBuilderAPI_MakeFace mf(outerWire, Standard_True);
    const double *conics = NULL;
    NSUInteger conicCount = 0;
    if (holeConics != nil) {
        conics = (const double *)holeConics.bytes;
        conicCount = holeConics.length / (5 * sizeof(double));
    }
    NSUInteger index = 0;
    for (NSData *hole in holes) {
        TopoDS_Wire hw;
        if (index < conicCount) hw = ConicWire(conics + index * 5, z);
        if (hw.IsNull()) {
            NSData *hs = (holeSegments != nil && index < holeSegments.count)
                ? holeSegments[index] : nil;
            if (hs != nil && hs.length > 0) hw = SegWire(hs, z);
        }
        if (hw.IsNull()) {
            if (hole.length < 3 * 2 * (NSInteger)sizeof(double)) { index++; continue; }
            hw = PolyWire(hole, z);
        }
        hw.Reverse();  // inner boundary opposes the outer sense
        mf.Add(hw);
        index++;
    }
    if (!mf.IsDone()) return TopoDS_Face();
    return mf.Face();
}

/// plane-local → world, from the basis columns.
static gp_Trsf M3DBasisTransform(OCCTPlaneBasis *basis) {
    gp_Trsf t;
    t.SetValues(basis->_x[0], basis->_y[0], basis->_n[0], basis->_o[0],
                basis->_x[1], basis->_y[1], basis->_n[1], basis->_o[1],
                basis->_x[2], basis->_y[2], basis->_n[2], basis->_o[2]);
    return t;
}

+ (nullable OCCTShape *)extrudedShapeWithOuterLoop:(NSData *)outerLoop
                                        outerConic:(nullable NSData *)outerConic
                                             holes:(NSArray<NSData *> *)holes
                                        holeConics:(nullable NSData *)holeConics
                                     outerSegments:(nullable NSData *)outerSegments
                                      holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                              zMin:(double)zMin
                                              zMax:(double)zMax
                                             basis:(OCCTPlaneBasis *)basis {
    return [self extrudedShapeWithOuterLoop:outerLoop outerConic:outerConic
                                      holes:holes holeConics:holeConics
                              outerSegments:outerSegments
                               holeSegments:holeSegments
                                       zMin:zMin zMax:zMax basis:basis
                                    history:nil];
}

+ (nullable OCCTShape *)extrudedShapeWithOuterLoop:(NSData *)outerLoop
                                        outerConic:(nullable NSData *)outerConic
                                             holes:(NSArray<NSData *> *)holes
                                        holeConics:(nullable NSData *)holeConics
                                     outerSegments:(nullable NSData *)outerSegments
                                      holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                              zMin:(double)zMin
                                              zMax:(double)zMax
                                             basis:(OCCTPlaneBasis *)basis
                                           history:(nullable OCCTShapeHistory *)history {
    const double height = zMax - zMin;
    if (height <= 1e-9) return nil;
    try {
        const TopoDS_Face face = M3DProfileFace(outerLoop, outerConic, holes,
                                                 holeConics, outerSegments,
                                                 holeSegments, zMin);
        if (face.IsNull()) return nil;

        BRepPrimAPI_MakePrism prism(face, gp_Vec(0.0, 0.0, height));
        TopoDS_Shape solid = prism.Shape();
        // Copy=true: the transform COPIES every sub-shape, so prism faces are
        // NOT IsSame with world faces — ancestry must ride ModifiedShape().
        BRepBuilderAPI_Transform placer(solid, M3DBasisTransform(basis),
                                        Standard_True);
        TopoDS_Shape world = placer.Shape();

        if (history != nil && !world.IsNull()) {
            TopTools_IndexedMapOfShape worldFaces;
            TopExp::MapShapes(world, TopAbs_FACE, worldFaces);
            std::set<std::array<int32_t, 5>> rowSet;

            // A prism-output face's index in the FINAL world shape: hop 2 is
            // the copying transform, and the in-result gate still applies.
            auto worldIndexOf = [&](const TopoDS_Shape &prismFace) -> int32_t {
                try {
                    const TopoDS_Shape placed = placer.ModifiedShape(prismFace);
                    if (!placed.IsNull()) {
                        const int32_t index = worldFaces.FindIndex(placed);
                        if (index > 0) return index;
                    }
                } catch (...) {}
                return (int32_t)worldFaces.FindIndex(prismFace);
            };
            auto emit = [&](const TopoDS_Shape &prismShape, int32_t ordinal,
                            int32_t kind, int32_t subIndex, int32_t relation) {
                if (prismShape.IsNull()) return;
                if (prismShape.ShapeType() != TopAbs_FACE) return;
                const int32_t index = worldIndexOf(prismShape);
                if (index <= 0) return;
                if (rowSet.size() >= kM3DMaxHistoryRows) return;
                rowSet.insert({index, ordinal, kind, subIndex, relation});
            };

            // Caps: FirstShape is the base (the profile face's own image at
            // zMin), LastShape the top.
            try { emit(prism.FirstShape(), 0, 0, 1, 1); } catch (...) {}
            try { emit(prism.LastShape(), 0, 0, 2, 1); } catch (...) {}

            // Walls: one row per profile wire edge, per loop, in wire
            // construction order — the ordinal/subIndex convention the
            // header documents. Generated() on a prism edge is one of the
            // reliable OCCT histories; the phantom gate still guards it.
            int32_t ordinal = 0;
            for (TopExp_Explorer wires(face, TopAbs_WIRE); wires.More();
                 wires.Next(), ++ordinal) {
                int32_t subIndex = 1;
                for (TopExp_Explorer edges(wires.Current(), TopAbs_EDGE);
                     edges.More(); edges.Next(), ++subIndex) {
                    try {
                        const TopTools_ListOfShape &generated =
                            prism.Generated(edges.Current());
                        for (TopTools_ListIteratorOfListOfShape it(generated);
                             it.More(); it.Next()) {
                            emit(it.Value(), ordinal, 1, subIndex, 2);
                        }
                    } catch (...) {}
                }
            }

            std::vector<int32_t> packed;
            packed.reserve(rowSet.size() * 5);
            for (const auto &row : rowSet) {
                packed.insert(packed.end(), row.begin(), row.end());
            }
            history.rowCount = (NSInteger)rowSet.size();
            history.rows = [NSData dataWithBytes:packed.data()
                                          length:packed.size() * sizeof(int32_t)];
            history.truncatedByHeal = NO;
        }

        OCCTShape *out = [OCCTShape new];
        out->_shape = world;
        return out;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)primitiveShapeOfKind:(NSInteger)kind
                                           a:(double)a
                                           b:(double)b
                                           c:(double)c
                                   transform:(nullable NSData *)transform {
    try {
        TopoDS_Shape shape;
        switch (kind) {
            case 0:  // box: centered in x/y with base on z=0
                if (a <= 0 || b <= 0 || c <= 0) return nil;
                shape = BRepPrimAPI_MakeBox(gp_Pnt(-a / 2.0, -b / 2.0, 0.0), a, b, c).Shape();
                break;
            case 1:  // cylinder: base on z=0, axis +Z
                if (a <= 0 || b <= 0) return nil;
                shape = BRepPrimAPI_MakeCylinder(
                    gp_Ax2(gp_Pnt(0.0, 0.0, 0.0), gp_Dir(0.0, 0.0, 1.0)), a, b).Shape();
                break;
            default:  // sphere: centered at (0, 0, r) so it rests on z=0
                if (a <= 0) return nil;
                shape = BRepPrimAPI_MakeSphere(gp_Pnt(0.0, 0.0, a), a).Shape();
                break;
        }
        if (transform != nil && transform.length >= 12 * sizeof(double)) {
            const double *m = (const double *)transform.bytes;  // row-major 3x4
            gp_Trsf t;
            t.SetValues(m[0], m[1], m[2],  m[3],
                        m[4], m[5], m[6],  m[7],
                        m[8], m[9], m[10], m[11]);
            shape = BRepBuilderAPI_Transform(shape, t, Standard_True).Shape();
        }
        OCCTShape *out = [OCCTShape new];
        out->_shape = shape;
        return out;
    } catch (...) {
        return nil;
    }
}

// Ancestry for the sweep-family makers (revolve, pipe): walls are Generated
// from the profile's wire edges — the SAME row convention the extrude
// documents (ordinal = loop, kind 1, subIndex = wire-edge construction
// ordinal, relation generated) — and the caps are the profile face's
// start/end images (FirstShape/LastShape; a full 360° revolve has none,
// which the in-result gate handles for free). The profile face went through
// a COPYING transform before the maker, so input edges map through the
// placer's ModifiedShape first. The result shape is the maker's own output
// (no unify/heal hop here).
//
// revolMaker: MakeRevol::Generated() gates on BRepSweep IsUsed(), which is
// FALSE for edges of a CLOSED (full 360°) sweep whose lateral face was built
// but never flagged used — the planar annuli of a washer, for one. The
// underlying BRepSweep_Revol::Shape(edge) has no such gate, so when
// Generated() comes back empty we query it directly; the in-result check in
// emit() keeps phantom shapes out, same as everywhere else.
/// Sweep one profile WIRE along `spine` into a solid with the section kept
/// NORMAL to the path and polyline corners MITRED.
///
/// This replaced BRepOffsetAPI_MakePipe (2026-09-02). MakePipe along a
/// polyline wire TRANSLATES the profile along each edge without turning it,
/// so on a curved spine every chord is a skewed prism whose section is
/// oblique to the path: measured V/(A·L) = mean of cos(chord angle) — 0.69
/// for a 9-chord quarter arc, ~0 around a full helix — while BRepCheck
/// still called the solid valid. MakePipeShell with RightCorner transitions
/// and profile correction gives exactly A·L for a polyline, and follows a
/// smooth spine with a corrected-Frenet frame.
/// An EXACT helix edge for a sweep spine: a straight line in the (angle,
/// height) parameter space of a cylindrical surface, whose 3D curve OCCT
/// then builds to tolerance (a helix is not a rational curve, so it is a
/// tight B-spline; the volume matches area × true length to 1e-6). 13 or 14
/// doubles: axis point, axis direction, reference direction (angle 0),
/// radius, pitch, turns, start angle, optional left-handed flag — as
/// `OCCTKernel.sweepSolid` packs them. Positive pitch is right-handed about
/// the axis unless the optional 14th double is non-zero. Also reports the
/// start point and the exact start tangent so the section can be placed.
static bool M3DHelixWire(const double *h, size_t count, TopoDS_Wire &outWire,
                          gp_Pnt &startPoint, gp_Vec &startTangent) {
    const gp_Pnt axisPoint(h[0], h[1], h[2]);
    const gp_Vec axisV(h[3], h[4], h[5]), refV(h[6], h[7], h[8]);
    const double radius = h[9], pitch = h[10], turns = h[11], theta0 = h[12];
    const double sign = (count >= 14 && h[13] != 0.0) ? -1.0 : 1.0;
    if (!(radius > 1e-9) || !(turns > 0) || std::fabs(pitch) < 1e-12) return false;
    if (axisV.Magnitude() < 1e-12 || refV.Magnitude() < 1e-12) return false;
    const gp_Ax3 frame(axisPoint, gp_Dir(axisV), gp_Dir(refV));      // Z = axis, X = angle 0
    Handle(Geom_CylindricalSurface) cylinder = new Geom_CylindricalSurface(frame, radius);
    // One turn is (u, v) += (sign * 2π, pitch) on the cylinder's parameter plane.
    Handle(Geom2d_Line) line = new Geom2d_Line(gp_Pnt2d(theta0, 0.0), gp_Dir2d(sign * 2.0 * M_PI, pitch));
    const double paramLength = turns * std::sqrt(4.0 * M_PI * M_PI + pitch * pitch);
    BRepBuilderAPI_MakeEdge me(line, cylinder, 0.0, paramLength);
    if (!me.IsDone()) return false;
    TopoDS_Edge edge = me.Edge();
    // One B-spline span carries about one turn, and OCCT's default stops at 30
    // spans WITHOUT failing: past that the curve silently loses turns.
    const int spans = std::max(30, (int)std::ceil(std::min(turns, 10000.0)) * 4);
    if (!BRepLib::BuildCurves3d(edge, 1e-7, GeomAbs_C1, 14, spans)) return false;
    BRepBuilderAPI_MakeWire mw(edge);
    if (!mw.IsDone()) return false;
    outWire = mw.Wire();
    const gp_Vec X(frame.XDirection()), Y(frame.YDirection()), Z(frame.Direction());
    startPoint = axisPoint.Translated(X * (radius * std::cos(theta0)) + Y * (radius * std::sin(theta0)));
    startTangent = (X * (-radius * std::sin(theta0)) + Y * (radius * std::cos(theta0))) * sign
                 + Z * (pitch / (2.0 * M_PI));
    return true;
}

static TopoDS_Shape M3DPipeShellSolid(const TopoDS_Wire &profile,
                                       BRepOffsetAPI_MakePipeShell &mk,
                                       bool frenet = false) {
    // Frenet along a smooth helix keeps the section's orientation to the
    // axis constant (a thread); corrected Frenet handles polylines.
    mk.SetMode(frenet ? Standard_True : Standard_False);
    mk.SetTransitionMode(BRepBuilderAPI_RightCorner);    // mitre at corners
    // No WithContact / WithCorrection: both make the shell sweep a transformed
    // COPY of the profile and key its history by the copy's edges, which are
    // unreachable — the caller rotates the section normal to the spine itself
    // (and keeps the edge map for the history). The profile passed here must
    // already sit at the spine start, normal to its first segment.
    mk.Add(profile, Standard_False, Standard_False);
    mk.Build();
    if (!mk.IsDone()) return TopoDS_Shape();
    if (!mk.MakeSolid()) return TopoDS_Shape();
    return mk.Shape();
}

/// The face of `solid` bounded by every edge of `sectionWire` — the cap a
/// pipe shell's first/last section wire closes (PipeShell reports the
/// section WIRES as First/LastShape, and the history wants the faces).
static TopoDS_Shape M3DCapFace(const TopoDS_Shape &solid, const TopoDS_Shape &section) {
    if (solid.IsNull() || section.IsNull()) return TopoDS_Shape();
    // After MakeSolid a pipe shell's First/LastShape ARE the cap faces.
    if (section.ShapeType() == TopAbs_FACE) return section;
    // A section wire: the cap is the face whose edge set EQUALS the wire's.
    // Merely containing them is not enough — a one-edge (circular) section's
    // only edge is shared with the lateral wall next to the cap, and that
    // wall would be found first (it was: caps landed on wall faces, every
    // face got two names, and the naming dropped them all as ambiguous).
    TopTools_IndexedMapOfShape wireEdges;
    TopExp::MapShapes(section, TopAbs_EDGE, wireEdges);
    if (wireEdges.Extent() == 0) return TopoDS_Shape();
    for (TopExp_Explorer f(solid, TopAbs_FACE); f.More(); f.Next()) {
        TopTools_IndexedMapOfShape faceEdges;
        TopExp::MapShapes(f.Current(), TopAbs_EDGE, faceEdges);
        if (faceEdges.Extent() != wireEdges.Extent()) continue;
        bool all = true;
        for (Standard_Integer i = 1; i <= wireEdges.Extent() && all; ++i) {
            if (!faceEdges.Contains(wireEdges(i))) all = false;
        }
        if (all) return f.Current();
    }
    return TopoDS_Shape();
}

static void M3DFillSweepHistory(OCCTShapeHistory *history,
                                 BRepPrimAPI_MakeSweep &mk,
                                 BRepBuilderAPI_Transform &placer,
                                 const TopoDS_Face &localFace,
                                 const TopoDS_Shape &finalShape,
                                 BRepPrimAPI_MakeRevol *revolMaker = nullptr,
                                 const TopoDS_Shape &firstCap = TopoDS_Shape(),
                                 const TopoDS_Shape &lastCap = TopoDS_Shape(),
                                 const TopTools_DataMapOfShapeShape *profileToSection = nullptr) {
    if (history == nil || finalShape.IsNull()) return;
    TopTools_IndexedMapOfShape finalFaces;
    TopExp::MapShapes(finalShape, TopAbs_FACE, finalFaces);
    std::set<std::array<int32_t, 5>> rowSet;
    auto emit = [&](const TopoDS_Shape &shape, int32_t ordinal, int32_t kind,
                    int32_t subIndex, int32_t relation) {
        if (shape.IsNull() || rowSet.size() >= kM3DMaxHistoryRows) return;
        if (shape.ShapeType() == TopAbs_FACE) {
            const int32_t index = (int32_t)finalFaces.FindIndex(shape);
            if (index > 0) rowSet.insert({index, ordinal, kind, subIndex, relation});
        } else if (shape.ShapeType() < TopAbs_FACE) {
            // Higher-level report: demote to faces, as everywhere.
            for (TopExp_Explorer ex(shape, TopAbs_FACE); ex.More(); ex.Next()) {
                const int32_t index = (int32_t)finalFaces.FindIndex(ex.Current());
                if (index > 0 && rowSet.size() < kM3DMaxHistoryRows) {
                    rowSet.insert({index, ordinal, kind, subIndex, relation});
                }
            }
        }
    };
    // Caps: a pipe shell hands its section WIRES back as First/LastShape, so
    // the caller finds the faces they bound and passes them in; the sweeps
    // whose First/LastShape are already faces pass nothing.
    try { emit(firstCap.IsNull() ? mk.FirstShape() : firstCap, 0, 0, 1, 1); } catch (...) {}
    try { emit(lastCap.IsNull() ? mk.LastShape() : lastCap, 0, 0, 2, 1); } catch (...) {}
    int32_t ordinal = 0;
    for (TopExp_Explorer wires(localFace, TopAbs_WIRE); wires.More();
         wires.Next(), ++ordinal) {
        int32_t subIndex = 1;
        for (TopExp_Explorer edges(wires.Current(), TopAbs_EDGE);
             edges.More(); edges.Next(), ++subIndex) {
            try {
                TopoDS_Shape placed = placer.ModifiedShape(edges.Current());
                if (placed.IsNull()) continue;
                // A pipe shell with profile correction works on a transformed
                // COPY of the profile, so its history is keyed by the first
                // section's edges, not the placed ones: translate when told.
                if (profileToSection != nullptr && profileToSection->IsBound(placed)) {
                    placed = profileToSection->Find(placed);
                }
                const TopTools_ListOfShape &generated = mk.Generated(placed);
                for (TopTools_ListIteratorOfListOfShape it(generated);
                     it.More(); it.Next()) {
                    emit(it.Value(), ordinal, 1, subIndex, 2);
                }
                if (generated.IsEmpty() && revolMaker != nullptr) {
                    // Shape(aGenS) is non-const only because it can build
                    // lazily; post-Build it is a lookup.
                    emit(const_cast<BRepSweep_Revol &>(revolMaker->Revol())
                             .Shape(placed),
                         ordinal, 1, subIndex, 2);
                }
            } catch (...) {
                // "No history for this edge" — never an error.
            }
        }
    }
    std::vector<int32_t> packed;
    packed.reserve(rowSet.size() * 5);
    for (const auto &row : rowSet) {
        packed.insert(packed.end(), row.begin(), row.end());
    }
    history.rowCount = (NSInteger)rowSet.size();
    history.rows = [NSData dataWithBytes:packed.data()
                                  length:packed.size() * sizeof(int32_t)];
    history.truncatedByHeal = NO;
}

// Ancestry for a ThruSections loft. Same row convention as the sweep family
// (ordinal = loop 0, kind 1 = edge, subIndex = wire-edge construction ordinal,
// relation generated), so `extrudeNames` names the walls from the FIRST
// section's profile edges and the caps from FirstShape/LastShape. ThruSections
// exposes `GeneratedFace(edge)` directly (one lateral face per section edge —
// no per-edge Generated list), so we query it on the first placed wire's
// edges; the in-result gate drops anything ThruSections rebuilt past
// recognition, leaving that wall to signatures.
static void M3DFillLoftHistory(OCCTShapeHistory *history,
                                BRepOffsetAPI_ThruSections &mk,
                                const std::vector<TopoDS_Wire> &placedWires,
                                bool ruled,
                                const TopoDS_Shape &finalShape) {
    if (history == nil || finalShape.IsNull() || placedWires.empty()) return;
    TopTools_IndexedMapOfShape finalFaces;
    TopExp::MapShapes(finalShape, TopAbs_FACE, finalFaces);
    std::set<std::array<int32_t, 5>> rowSet;
    auto emit = [&](const TopoDS_Shape &shape, int32_t ordinal, int32_t kind,
                    int32_t subIndex, int32_t relation) {
        if (shape.IsNull() || rowSet.size() >= kM3DMaxHistoryRows) return;
        if (shape.ShapeType() == TopAbs_FACE) {
            const int32_t index = (int32_t)finalFaces.FindIndex(shape);
            if (index > 0) rowSet.insert({index, ordinal, kind, subIndex, relation});
        } else if (shape.ShapeType() < TopAbs_FACE) {
            for (TopExp_Explorer ex(shape, TopAbs_FACE); ex.More(); ex.Next()) {
                const int32_t index = (int32_t)finalFaces.FindIndex(ex.Current());
                if (index > 0 && rowSet.size() < kM3DMaxHistoryRows) {
                    rowSet.insert({index, ordinal, kind, subIndex, relation});
                }
            }
        }
    };
    try { emit(mk.FirstShape(), 0, 0, 1, 1); } catch (...) {}
    try { emit(mk.LastShape(), 0, 0, 2, 1); } catch (...) {}
    // A smooth loft has ONE lateral face per first-section edge. A RULED loft
    // has one band per consecutive pair of sections, generated from the
    // earlier section's edges — so query every section but the last, with
    // the same edge ordinal, and both bands of a symmetric draft carry the
    // profile edge's name.
    const size_t wires = ruled ? placedWires.size() - 1 : 1;
    for (size_t w = 0; w < wires; ++w) {
        int32_t subIndex = 1;
        for (TopExp_Explorer edges(placedWires[w], TopAbs_EDGE); edges.More();
             edges.Next(), ++subIndex) {
            try {
                emit(mk.GeneratedFace(edges.Current()), 0, 1, subIndex, 2);
            } catch (...) {
                // "No face for this edge" — never an error.
            }
        }
    }
    std::vector<int32_t> packed;
    packed.reserve(rowSet.size() * 5);
    for (const auto &row : rowSet) {
        packed.insert(packed.end(), row.begin(), row.end());
    }
    history.rowCount = (NSInteger)rowSet.size();
    history.rows = [NSData dataWithBytes:packed.data()
                                  length:packed.size() * sizeof(int32_t)];
    history.truncatedByHeal = NO;
}

+ (nullable OCCTShape *)revolvedShapeWithOuterLoop:(NSData *)outerLoop
                                        outerConic:(nullable NSData *)outerConic
                                             holes:(NSArray<NSData *> *)holes
                                        holeConics:(nullable NSData *)holeConics
                                     outerSegments:(nullable NSData *)outerSegments
                                      holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                             basis:(OCCTPlaneBasis *)basis
                                              axis:(NSData *)axis
                                             angle:(double)angle {
    return [self revolvedShapeWithOuterLoop:outerLoop outerConic:outerConic
                                      holes:holes holeConics:holeConics
                              outerSegments:outerSegments
                               holeSegments:holeSegments basis:basis
                                       axis:axis angle:angle history:nil];
}

+ (nullable OCCTShape *)revolvedShapeWithOuterLoop:(NSData *)outerLoop
                                        outerConic:(nullable NSData *)outerConic
                                             holes:(NSArray<NSData *> *)holes
                                        holeConics:(nullable NSData *)holeConics
                                     outerSegments:(nullable NSData *)outerSegments
                                      holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                             basis:(OCCTPlaneBasis *)basis
                                              axis:(NSData *)axis
                                             angle:(double)angle
                                           history:(nullable OCCTShapeHistory *)history {
    if (axis.length < 6 * sizeof(double)) return nil;
    if (!(fabs(angle) > 1e-9)) return nil;
    const double *a = (const double *)axis.bytes;
    const double dl = sqrt(a[3]*a[3] + a[4]*a[4] + a[5]*a[5]);
    if (!(dl > 1e-12)) return nil;
    try {
        const TopoDS_Face face = M3DProfileFace(outerLoop, outerConic, holes,
                                                 holeConics, outerSegments,
                                                 holeSegments, 0.0);
        if (face.IsNull()) return nil;
        // Into world space first, because the axis is given in world space —
        // cheaper and less error-prone than mapping the axis into the profile's
        // own frame.
        BRepBuilderAPI_Transform placer(face, M3DBasisTransform(basis),
                                        Standard_True);
        const TopoDS_Shape worldFace = placer.Shape();
        gp_Ax1 ax(gp_Pnt(a[0], a[1], a[2]), gp_Dir(a[3]/dl, a[4]/dl, a[5]/dl));
        BRepPrimAPI_MakeRevol mk(worldFace, ax, angle);
        mk.Build();
        if (!mk.IsDone()) return nil;
        const TopoDS_Shape solid = mk.Shape();
        if (solid.IsNull()) return nil;
        M3DFillSweepHistory(history, mk, placer, face, solid, &mk);
        OCCTShape *out = [OCCTShape new];
        out->_shape = solid;
        return out;
    } catch (...) {
        // A profile that crosses or touches the axis is a legitimate user
        // mistake; the mesh path reports it as empty geometry.
        return nil;
    }
}

+ (nullable OCCTShape *)loftedShapeWithOuterLoops:(NSArray<NSData *> *)outerLoops
                                      outerConics:(NSArray<NSData *> *)outerConics
                                    outerSegments:(NSArray<NSData *> *)outerSegments
                                           bases:(NSArray<OCCTPlaneBasis *> *)bases {
    return [self loftedShapeWithOuterLoops:outerLoops outerConics:outerConics
                             outerSegments:outerSegments bases:bases history:nil];
}

+ (nullable OCCTShape *)loftedShapeWithOuterLoops:(NSArray<NSData *> *)outerLoops
                                      outerConics:(NSArray<NSData *> *)outerConics
                                    outerSegments:(NSArray<NSData *> *)outerSegments
                                           bases:(NSArray<OCCTPlaneBasis *> *)bases
                                          history:(nullable OCCTShapeHistory *)history {
    return [self loftedShapeWithOuterLoops:outerLoops outerConics:outerConics
                             outerSegments:outerSegments bases:bases
                                     ruled:NO history:history];
}

+ (nullable OCCTShape *)loftedShapeWithOuterLoops:(NSArray<NSData *> *)outerLoops
                                      outerConics:(NSArray<NSData *> *)outerConics
                                    outerSegments:(NSArray<NSData *> *)outerSegments
                                           bases:(NSArray<OCCTPlaneBasis *> *)bases
                                            ruled:(BOOL)ruled
                                          history:(nullable OCCTShapeHistory *)history {
    if (outerLoops.count < 2 || bases.count != outerLoops.count) return nil;
    try {
        BRepOffsetAPI_ThruSections mk(Standard_True /* solid */,
                                      ruled ? Standard_True : Standard_False);
        std::vector<TopoDS_Wire> placedWires;
        for (NSUInteger i = 0; i < outerLoops.count; ++i) {
            NSData *conic = (i < outerConics.count && outerConics[i].length > 0)
                ? outerConics[i] : nil;
            NSData *segs = (i < outerSegments.count && outerSegments[i].length > 0)
                ? outerSegments[i] : nil;
            TopoDS_Wire wire;
            if (conic != nil && conic.length >= 5 * sizeof(double)) {
                wire = ConicWire((const double *)conic.bytes, 0.0);
            }
            if (wire.IsNull() && segs != nil) wire = SegWire(segs, 0.0);
            if (wire.IsNull()) {
                if (outerLoops[i].length < 3 * 2 * (NSInteger)sizeof(double)) return nil;
                wire = PolyWire(outerLoops[i], 0.0);
            }
            if (wire.IsNull()) return nil;
            const TopoDS_Shape placed = BRepBuilderAPI_Transform(
                wire, M3DBasisTransform(bases[i]), Standard_True).Shape();
            const TopoDS_Wire placedWire = TopoDS::Wire(placed);
            placedWires.push_back(placedWire);
            mk.AddWire(placedWire);
        }
        mk.Build();
        if (!mk.IsDone()) return nil;
        const TopoDS_Shape solid = mk.Shape();
        if (solid.IsNull()) return nil;
        M3DFillLoftHistory(history, mk, placedWires, ruled, solid);
        OCCTShape *out = [OCCTShape new];
        out->_shape = solid;
        return out;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)sweptShapeWithOuterLoop:(NSData *)outerLoop
                                     outerConic:(nullable NSData *)outerConic
                                          holes:(NSArray<NSData *> *)holes
                                     holeConics:(nullable NSData *)holeConics
                                  outerSegments:(nullable NSData *)outerSegments
                                   holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                          basis:(OCCTPlaneBasis *)basis
                                          spine:(NSData *)spine {
    return [self sweptShapeWithOuterLoop:outerLoop outerConic:outerConic
                                   holes:holes holeConics:holeConics
                           outerSegments:outerSegments
                            holeSegments:holeSegments basis:basis
                                   spine:spine helix:nil history:nil];
}

+ (nullable OCCTShape *)sweptShapeWithOuterLoop:(NSData *)outerLoop
                                     outerConic:(nullable NSData *)outerConic
                                          holes:(NSArray<NSData *> *)holes
                                     holeConics:(nullable NSData *)holeConics
                                  outerSegments:(nullable NSData *)outerSegments
                                   holeSegments:(nullable NSArray<NSData *> *)holeSegments
                                          basis:(OCCTPlaneBasis *)basis
                                          spine:(NSData *)spine
                                          helix:(nullable NSData *)helix
                                        history:(nullable OCCTShapeHistory *)history {
    const NSUInteger points = spine.length / (3 * sizeof(double));
    if (points < 2) return nil;
    const double *s = (const double *)spine.bytes;
    const bool exactHelix = (helix != nil && helix.length >= 13 * sizeof(double));
    try {
        const TopoDS_Face face = M3DProfileFace(outerLoop, outerConic, holes,
                                                 holeConics, outerSegments,
                                                 holeSegments, 0.0);
        if (face.IsNull()) return nil;
        BRepBuilderAPI_Transform placer(face, M3DBasisTransform(basis),
                                        Standard_True);
        const TopoDS_Shape worldFace = placer.Shape();

        // The spine: an EXACT helix when the spec is given (the polyline then
        // only came along for the render), else the polyline itself. Either
        // way the section is placed at the spine's start, normal to its true
        // opening tangent.
        TopoDS_Wire spineWire;
        gp_Pnt startPoint(s[0], s[1], s[2]);
        gp_Vec startTangent(startPoint, gp_Pnt(s[3], s[4], s[5]));
        if (exactHelix) {
            if (!M3DHelixWire((const double *)helix.bytes, helix.length / sizeof(double), spineWire, startPoint, startTangent)) return nil;
        } else {
            BRepBuilderAPI_MakePolygon poly;
            for (NSUInteger i = 0; i < points; ++i) {
                poly.Add(gp_Pnt(s[3*i], s[3*i+1], s[3*i+2]));
            }
            if (!poly.IsDone()) return nil;
            spineWire = poly.Wire();
        }
        if (spineWire.IsNull()) return nil;

        // The OUTER wire sweeps into the solid (see M3DPipeShellSolid for why
        // not MakePipe); each hole wire sweeps the same way and is cut out.
        //
        // The section is first turned NORMAL to the spine's opening segment by
        // a transform of our own (pivot: the spine start), never by the pipe
        // shell's WithCorrection — that sweeps a transformed COPY whose edges
        // key the history and are unreachable. Our rotator's ModifiedShape
        // keeps placed edge -> section edge, so face ancestry survives. When
        // the profile is already normal (every exec sweep is), nothing moves.
        TopoDS_Face sectionFace = TopoDS::Face(worldFace);
        TopTools_DataMapOfShapeShape placedToSection;
        {
            const gp_Pnt start = startPoint;
            const gp_Vec along = startTangent;
            Handle(Geom_Plane) plane = Handle(Geom_Plane)::DownCast(BRep_Tool::Surface(sectionFace));
            if (!plane.IsNull() && along.Magnitude() > 1e-12) {
                const gp_Dir t(along);
                gp_Dir n = plane->Axis().Direction();
                if (n.Dot(t) < 0) n.Reverse();
                const double cosine = n.Dot(t);
                const gp_Vec axis = gp_Vec(n).Crossed(gp_Vec(t));
                if (cosine < 1.0 - 1e-12 && axis.Magnitude() > 1e-12) {
                    gp_Trsf rot;
                    rot.SetRotation(gp_Ax1(start, gp_Dir(axis)),
                                    std::acos(std::max(-1.0, std::min(1.0, cosine))));
                    BRepBuilderAPI_Transform rotator(sectionFace, rot, Standard_True);
                    for (TopExp_Explorer e(sectionFace, TopAbs_EDGE); e.More(); e.Next()) {
                        placedToSection.Bind(e.Current(), rotator.ModifiedShape(e.Current()));
                    }
                    sectionFace = TopoDS::Face(rotator.Shape());
                }
            }
        }
        const TopoDS_Wire outerWire = BRepTools::OuterWire(sectionFace);
        if (outerWire.IsNull()) return nil;
        BRepOffsetAPI_MakePipeShell mk(spineWire);
        TopoDS_Shape solid = M3DPipeShellSolid(outerWire, mk, exactHelix);
        if (solid.IsNull()) return nil;
        const TopoDS_Shape firstCap = M3DCapFace(solid, mk.FirstShape());
        const TopoDS_Shape lastCap = M3DCapFace(solid, mk.LastShape());
        const TopTools_DataMapOfShapeShape &profileToSection = placedToSection;
        for (TopExp_Explorer w(sectionFace, TopAbs_WIRE); w.More(); w.Next()) {
            if (w.Current().IsSame(outerWire)) continue;
            BRepOffsetAPI_MakePipeShell hm(spineWire);
            const TopoDS_Shape tube = M3DPipeShellSolid(TopoDS::Wire(w.Current()), hm, exactHelix);
            if (tube.IsNull()) return nil;
            BRepAlgoAPI_Cut cut;
            M3DBuildBoolean(cut, solid, tube);
            if (!cut.IsDone() || cut.Shape().IsNull()) return nil;
            solid = cut.Shape();
        }
        M3DFillSweepHistory(history, mk, placer, face, solid, nullptr, firstCap, lastCap,
                             &profileToSection);
        OCCTShape *out = [OCCTShape new];
        out->_shape = solid;
        return out;
    } catch (...) {
        return nil;
    }
}

/// The exact spine of a designed sweep (see `pipedShapeWithOuterLoop:` for
/// the records). A null wire on any bad piece.
static TopoDS_Wire M3DSweepPathWire(NSData *path) {
    const double *p = (const double *)path.bytes;
    const size_t total = path.length / sizeof(double);
    BRepBuilderAPI_MakeWire mw;
    size_t i = 0;
    auto at = [&](size_t k) { return gp_Pnt(p[k], p[k + 1], p[k + 2]); };
    while (i < total) {
        const int kind = (int)p[i++];
        TopoDS_Edge edge;
        if (kind == 0) {
            if (i + 6 > total) return TopoDS_Wire();
            BRepBuilderAPI_MakeEdge me(at(i), at(i + 3));
            if (!me.IsDone()) return TopoDS_Wire();
            edge = me.Edge();
            i += 6;
        } else if (kind == 1) {
            if (i + 9 > total) return TopoDS_Wire();
            GC_MakeArcOfCircle arc(at(i), at(i + 3), at(i + 6));
            if (!arc.IsDone()) return TopoDS_Wire();
            BRepBuilderAPI_MakeEdge me(arc.Value());
            if (!me.IsDone()) return TopoDS_Wire();
            edge = me.Edge();
            i += 9;
        } else {
            if (i >= total) return TopoDS_Wire();
            const size_t spans = (size_t)p[i++];
            if (spans < 1 || i + spans + 3 * (3 * spans + 1) > total) return TopoDS_Wire();
            const double *intervals = p + i;
            i += spans;
            TColgp_Array1OfPnt poles(1, (Standard_Integer)(3 * spans + 1));
            for (size_t k = 0; k < 3 * spans + 1; ++k) {
                poles.SetValue((Standard_Integer)k + 1, at(i + 3 * k));
            }
            i += 3 * (3 * spans + 1);
            TColStd_Array1OfReal knots(1, (Standard_Integer)(spans + 1));
            TColStd_Array1OfInteger mults(1, (Standard_Integer)(spans + 1));
            double t = 0;
            knots.SetValue(1, 0.0);
            mults.SetValue(1, 4);
            for (size_t k = 0; k < spans; ++k) {
                t += std::max(std::fabs(intervals[k]), 1e-9);
                knots.SetValue((Standard_Integer)k + 2, t);
                mults.SetValue((Standard_Integer)k + 2, k + 1 == spans ? 4 : 3);
            }
            Handle(Geom_BSplineCurve) curve = new Geom_BSplineCurve(poles, knots, mults, 3);
            // Smooth joints lose their extra knots; a real kink keeps them.
            for (Standard_Integer k = curve->NbKnots() - 1; k >= 2; --k) {
                try { curve->RemoveKnot(k, 2, 1.0e-6); } catch (...) {}
            }
            BRepBuilderAPI_MakeEdge me(curve);
            if (!me.IsDone()) return TopoDS_Wire();
            edge = me.Edge();
        }
        mw.Add(edge);
        if (!mw.IsDone()) return TopoDS_Wire();
    }
    return mw.IsDone() ? mw.Wire() : TopoDS_Wire();
}

/// `shape` (drawn on z = 0) placed by an affine map of 9 doubles: origin,
/// image of x, image of y. A rigid turn with an even scale stays a gp_Trsf,
/// which keeps lines and circles; anything else goes through splines.
static TopoDS_Shape M3DPlaceSection(const TopoDS_Shape &shape, const double *m) {
    const gp_Vec x(m[3], m[4], m[5]), y(m[6], m[7], m[8]);
    const double lx = x.Magnitude(), ly = y.Magnitude();
    if (!(lx > 1e-9) || !(ly > 1e-9)) return TopoDS_Shape();
    const gp_Vec cross = x.Crossed(y);
    if (!(cross.Magnitude() > 1e-9 * lx * ly)) return TopoDS_Shape();
    const gp_Vec n = cross.Normalized() * lx;
    if (std::fabs(lx - ly) < 1e-9 * lx && std::fabs(x.Dot(y)) < 1e-9 * lx * ly) {
        gp_Trsf t;
        t.SetValues(x.X(), y.X(), n.X(), m[0], x.Y(), y.Y(), n.Y(), m[1], x.Z(), y.Z(), n.Z(), m[2]);
        return BRepBuilderAPI_Transform(shape, t, Standard_True).Shape();
    }
    gp_GTrsf g;
    for (int r = 1; r <= 3; ++r) {
        g.SetValue(r, 1, x.Coord(r));
        g.SetValue(r, 2, y.Coord(r));
        g.SetValue(r, 3, n.Coord(r));
        g.SetValue(r, 4, m[r - 1]);
    }
    return BRepBuilderAPI_GTransform(shape, g, Standard_True).Shape();
}

+ (nullable OCCTShape *)pipedShapeWithOuterLoop:(NSData *)outerLoop
                                     outerConic:(nullable NSData *)outerConic
                                  outerSegments:(nullable NSData *)outerSegments
                                          basis:(OCCTPlaneBasis *)basis
                                           path:(NSData *)path
                                          fixed:(BOOL)fixed
                                   roundCorners:(BOOL)roundCorners
                                        history:(nullable OCCTShapeHistory *)history {
    try {
        const TopoDS_Face face = M3DProfileFace(outerLoop, outerConic, @[], nil,
                                                 outerSegments, nil, 0.0);
        if (face.IsNull()) return nil;
        BRepBuilderAPI_Transform placer(face, M3DBasisTransform(basis), Standard_True);
        const TopoDS_Wire section = BRepTools::OuterWire(TopoDS::Face(placer.Shape()));
        const TopoDS_Wire spine = M3DSweepPathWire(path);
        if (section.IsNull() || spine.IsNull()) return nil;
        BRepOffsetAPI_MakePipeShell mk(spine);
        if (fixed) {
            mk.SetMode(gp_Ax2(gp_Pnt(basis->_o[0], basis->_o[1], basis->_o[2]),
                              gp_Dir(basis->_n[0], basis->_n[1], basis->_n[2]),
                              gp_Dir(basis->_x[0], basis->_x[1], basis->_x[2])));
            // The section never turns, so neighbouring pieces already meet.
            mk.SetTransitionMode(BRepBuilderAPI_Transformed);
        } else {
            mk.SetMode(Standard_False);
            mk.SetTransitionMode(roundCorners ? BRepBuilderAPI_RoundCorner : BRepBuilderAPI_RightCorner);
        }
        mk.Add(section, Standard_False, Standard_False);
        mk.Build();
        if (!mk.IsDone() || !mk.MakeSolid()) return nil;
        const TopoDS_Shape solid = mk.Shape();
        if (solid.IsNull()) return nil;
        M3DFillSweepHistory(history, mk, placer, face, solid, nullptr,
                             M3DCapFace(solid, mk.FirstShape()), M3DCapFace(solid, mk.LastShape()));
        OCCTShape *out = [OCCTShape new];
        out->_shape = solid;
        return out;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)skinnedShapeWithOuterLoop:(NSData *)outerLoop
                                       outerConic:(nullable NSData *)outerConic
                                    outerSegments:(nullable NSData *)outerSegments
                                         sections:(NSData *)sections
                                            ruled:(BOOL)ruled {
    const size_t count = sections.length / (9 * sizeof(double));
    if (count < 2) return nil;
    const double *m = (const double *)sections.bytes;
    try {
        const TopoDS_Face face = M3DProfileFace(outerLoop, outerConic, @[], nil,
                                                 outerSegments, nil, 0.0);
        if (face.IsNull()) return nil;
        const TopoDS_Wire wire = BRepTools::OuterWire(face);
        BRepOffsetAPI_ThruSections mk(Standard_True, ruled ? Standard_True : Standard_False);
        // Every section is the same wire: matching them up again could only
        // turn one against the next.
        mk.CheckCompatibility(Standard_False);
        for (size_t i = 0; i < count; ++i) {
            const TopoDS_Shape placed = M3DPlaceSection(wire, m + 9 * i);
            if (placed.IsNull()) return nil;
            mk.AddWire(TopoDS::Wire(placed));
        }
        mk.Build();
        if (!mk.IsDone() || mk.Shape().IsNull()) return nil;
        OCCTShape *out = [OCCTShape new];
        out->_shape = mk.Shape();
        return out;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)bendShapeWithOuterLoop:(NSData *)outerLoop
                                    outerConic:(nullable NSData *)outerConic
                                 outerSegments:(nullable NSData *)outerSegments
                                       section:(NSData *)section
                                          bend:(NSData *)bend
                                         angle:(double)angle
                                         empty:(BOOL *)empty {
    *empty = NO;
    if (section.length < 9 * sizeof(double) || bend.length < 9 * sizeof(double)) return nil;
    const double *b = (const double *)bend.bytes;
    try {
        const TopoDS_Face face = M3DProfileFace(outerLoop, outerConic, @[], nil,
                                                 outerSegments, nil, 0.0);
        if (face.IsNull()) return nil;
        const TopoDS_Shape placed = M3DPlaceSection(face, (const double *)section.bytes);
        if (placed.IsNull()) return nil;
        Bnd_Box box;
        BRepBndLib::Add(placed, box);
        const gp_Pnt pivot(b[0], b[1], b[2]);
        box.Add(pivot);
        const double reach = 2.0 * std::sqrt(box.SquareExtent()) + 1.0;
        const gp_Vec axis = gp_Vec(gp_Dir(b[3], b[4], b[5])) * reach;
        const gp_Vec outward = gp_Vec(gp_Dir(b[6], b[7], b[8])) * reach;
        BRepBuilderAPI_MakePolygon half;
        half.Add(pivot.Translated(-axis));
        half.Add(pivot.Translated(axis));
        half.Add(pivot.Translated(axis + outward));
        half.Add(pivot.Translated(outward - axis));
        half.Close();
        BRepBuilderAPI_MakeFace halfFace(half.Wire(), Standard_True);
        if (!halfFace.IsDone()) return nil;
        BRepAlgoAPI_Common common(placed, halfFace.Face());
        if (!common.IsDone()) return nil;
        GProp_GProps props;
        BRepGProp::SurfaceProperties(common.Shape(), props);
        if (std::fabs(props.Mass()) < 1e-9) {
            *empty = YES;
            return nil;
        }
        BRepPrimAPI_MakeRevol mk(common.Shape(), gp_Ax1(pivot, gp_Dir(b[3], b[4], b[5])), angle);
        mk.Build();
        if (!mk.IsDone() || mk.Shape().IsNull()) return nil;
        OCCTShape *out = [OCCTShape new];
        out->_shape = mk.Shape();
        return out;
    } catch (...) {
        return nil;
    }
}

/// One screw-swept wire: a pipe shell along the exact helix with a CONSTANT
/// binormal equal to the axis. OCCT keeps the angular relation between the
/// section and that trihedron (T, N = axis x T, B = T x N) constant; on a
/// helix of constant pitch the trihedron at angle t is the start trihedron
/// turned by t about the axis and lifted, so the section, added in place
/// (no contact, no correction), moves by exactly the screw motion.
static TopoDS_Shape M3DCoilPipeSolid(const TopoDS_Wire &section,
                                      BRepOffsetAPI_MakePipeShell &mk,
                                      const gp_Dir &axisDir) {
    mk.SetMode(axisDir);
    mk.SetTransitionMode(BRepBuilderAPI_RightCorner);
    mk.Add(section, Standard_False, Standard_False);
    mk.Build();
    if (!mk.IsDone()) return TopoDS_Shape();
    if (!mk.MakeSolid()) return TopoDS_Shape();
    return mk.Shape();
}

/// One pending coil history row: the shape is tracked through every later
/// boolean, and only the final faces it lands on are emitted.
struct M3DCoilRow {
    int32_t ordinal, kind, subIndex, relation;
    TopoDS_Shape shape;
};

/// Carries every pending row through one cut: a shape the cut replaced moves
/// to all its replacements, a deleted one is dropped, an untouched one stays.
static void M3DCoilTrack(std::vector<M3DCoilRow> &rows, BRepAlgoAPI_Cut &cut) {
    std::vector<M3DCoilRow> next;
    next.reserve(rows.size());
    for (const M3DCoilRow &row : rows) {
        try {
            if (cut.IsDeleted(row.shape)) continue;
            const TopTools_ListOfShape &modified = cut.Modified(row.shape);
            if (modified.IsEmpty()) { next.push_back(row); continue; }
            for (TopTools_ListIteratorOfListOfShape it(modified); it.More(); it.Next()) {
                next.push_back({row.ordinal, row.kind, row.subIndex, row.relation, it.Value()});
            }
        } catch (...) {
            next.push_back(row);
        }
    }
    rows.swap(next);
}

/// Writes the tracked rows as final-face indices, in the sweep's row
/// convention (`M3DFillSweepHistory`), so `ElementNaming.extrudeNames` reads
/// them the same way.
static void M3DCoilEmitHistory(OCCTShapeHistory *history, const std::vector<M3DCoilRow> &rows,
                               const TopoDS_Shape &finalShape) {
    if (history == nil || finalShape.IsNull()) return;
    TopTools_IndexedMapOfShape finalFaces;
    TopExp::MapShapes(finalShape, TopAbs_FACE, finalFaces);
    std::set<std::array<int32_t, 5>> rowSet;
    for (const M3DCoilRow &row : rows) {
        if (row.shape.IsNull()) continue;
        for (TopExp_Explorer ex(row.shape, TopAbs_FACE); ex.More(); ex.Next()) {
            if (rowSet.size() >= kM3DMaxHistoryRows) break;
            const int32_t index = (int32_t)finalFaces.FindIndex(ex.Current());
            if (index > 0) rowSet.insert({index, row.ordinal, row.kind, row.subIndex, row.relation});
        }
    }
    std::vector<int32_t> packed;
    packed.reserve(rowSet.size() * 5);
    for (const auto &row : rowSet) packed.insert(packed.end(), row.begin(), row.end());
    history.rowCount = (NSInteger)rowSet.size();
    history.rows = [NSData dataWithBytes:packed.data() length:packed.size() * sizeof(int32_t)];
    history.truncatedByHeal = NO;
}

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
                                         history:(nullable OCCTShapeHistory *)history {
    if (axis.length < 6 * sizeof(double)) return nil;
    if (!(fabs(angle) > 1e-9) || !std::isfinite(angle) || !std::isfinite(elevation)) return nil;
    if (fabs(elevation) < 1e-9) {
        // No lift: an ordinary revolve, which cannot pass a full turn.
        if (fabs(angle) > 2.0 * M_PI + 1e-9) return nil;
        return [self revolvedShapeWithOuterLoop:outerLoop outerConic:outerConic
                                          holes:holes holeConics:holeConics
                                  outerSegments:outerSegments holeSegments:holeSegments
                                          basis:basis axis:axis angle:angle
                                        history:history];
    }
    const double *a = (const double *)axis.bytes;
    const double dl = sqrt(a[3]*a[3] + a[4]*a[4] + a[5]*a[5]);
    if (!(dl > 1e-12)) return nil;
    try {
        const TopoDS_Face face = M3DProfileFace(outerLoop, outerConic, holes,
                                                 holeConics, outerSegments,
                                                 holeSegments, 0.0);
        if (face.IsNull()) return nil;
        BRepBuilderAPI_Transform placer(face, M3DBasisTransform(basis), Standard_True);
        const TopoDS_Face worldFace = TopoDS::Face(placer.Shape());
        const gp_Pnt axisOrigin(a[0], a[1], a[2]);
        const gp_Dir axisDir(a[3]/dl, a[4]/dl, a[5]/dl);
        // The axis must lie in the profile's plane.
        Handle(Geom_Plane) plane = Handle(Geom_Plane)::DownCast(BRep_Tool::Surface(worldFace));
        if (plane.IsNull()) return nil;
        const gp_Pln pln = plane->Pln();
        if (fabs(pln.Axis().Direction().Dot(axisDir)) > 1e-6) return nil;
        if (pln.Distance(axisOrigin) > 1e-6) return nil;

        // Spine through the profile centroid: radius = its distance to the
        // axis, reference direction = from the axis towards it.
        GProp_GProps props;
        BRepGProp::SurfaceProperties(worldFace, props);
        const gp_Pnt c = props.CentreOfMass();
        const gp_Vec toC(axisOrigin, c);
        const gp_Pnt foot = axisOrigin.Translated(gp_Vec(axisDir) * toC.Dot(gp_Vec(axisDir)));
        const gp_Vec radial(foot, c);
        const double radius = radial.Magnitude();
        if (!(radius > 1e-6)) return nil;
        const double turns = fabs(angle) / (2.0 * M_PI);
        const double helix[14] = {
            foot.X(), foot.Y(), foot.Z(), axisDir.X(), axisDir.Y(), axisDir.Z(),
            radial.X() / radius, radial.Y() / radius, radial.Z() / radius,
            radius, elevation / turns, turns, 0.0, angle < 0 ? 1.0 : 0.0 };
        TopoDS_Wire spineWire;
        gp_Pnt startPoint;
        gp_Vec startTangent;
        if (!M3DHelixWire(helix, 14, spineWire, startPoint, startTangent)) return nil;

        const TopoDS_Wire outerWire = BRepTools::OuterWire(worldFace);
        if (outerWire.IsNull()) return nil;
        BRepOffsetAPI_MakePipeShell mk(spineWire);
        TopoDS_Shape solid = M3DCoilPipeSolid(outerWire, mk, axisDir);
        if (solid.IsNull()) return nil;
        const TopoDS_Shape firstCap = M3DCapFace(solid, mk.FirstShape());
        const TopoDS_Shape lastCap = M3DCapFace(solid, mk.LastShape());
        // History is collected as the solid builds, not read off the outer
        // pipe at the end: each hole's cut replaces the caps and brings in
        // the hole walls, which only that hole's own pipe knows. Ordinals
        // and sub indices follow M3DFillSweepHistory exactly (wire order in
        // the LOCAL face, edges 1-based in explorer order).
        std::vector<M3DCoilRow> rows;
        if (history != nil) {
            rows.push_back({0, 0, 1, 1, firstCap});
            rows.push_back({0, 0, 2, 1, lastCap});
        }
        auto collectWalls = [&](BRepOffsetAPI_MakePipeShell &maker, const TopoDS_Shape &localWire,
                                int32_t ordinal) {
            if (history == nil) return;
            int32_t subIndex = 1;
            for (TopExp_Explorer e(localWire, TopAbs_EDGE); e.More(); e.Next(), ++subIndex) {
                try {
                    const TopoDS_Shape placed = placer.ModifiedShape(e.Current());
                    if (placed.IsNull()) continue;
                    const TopTools_ListOfShape &generated = maker.Generated(placed);
                    for (TopTools_ListIteratorOfListOfShape it(generated); it.More(); it.Next()) {
                        rows.push_back({ordinal, 1, subIndex, 2, it.Value()});
                    }
                } catch (...) {
                    // No history for this edge: never an error.
                }
            }
        };
        int32_t ordinal = 0;
        for (TopExp_Explorer lw(face, TopAbs_WIRE); lw.More(); lw.Next(), ++ordinal) {
            const TopoDS_Shape placedWire = placer.ModifiedShape(lw.Current());
            if (placedWire.IsSame(outerWire)) {
                collectWalls(mk, lw.Current(), ordinal);
                break;
            }
        }
        ordinal = 0;
        for (TopExp_Explorer lw(face, TopAbs_WIRE); lw.More(); lw.Next(), ++ordinal) {
            const TopoDS_Shape placedWire = placer.ModifiedShape(lw.Current());
            if (placedWire.IsNull()) return nil;
            if (placedWire.IsSame(outerWire)) continue;
            BRepOffsetAPI_MakePipeShell hm(spineWire);
            const TopoDS_Shape tube = M3DCoilPipeSolid(TopoDS::Wire(placedWire), hm, axisDir);
            if (tube.IsNull()) return nil;
            collectWalls(hm, lw.Current(), ordinal);
            BRepAlgoAPI_Cut cut;
            M3DBuildBoolean(cut, solid, tube);
            if (!cut.IsDone() || cut.Shape().IsNull()) return nil;
            if (history != nil) M3DCoilTrack(rows, cut);
            solid = cut.Shape();
        }
        // A profile touching the axis builds a solid with a degenerate wall
        // on the axis that BRepCheck rejects: refuse it here, cleanly.
        if (!BRepCheck_Analyzer(solid).IsValid()) return nil;
        // BRepCheck passes a coil whose walls stray from the helix, so hold the
        // volume to the exact one: area x the path of the centroid about the
        // axis (the lift adds nothing). `props` is the section with its holes.
        // (`M3DVolume` integrates per span; the default rule is 1.6 % off on 50
        // turns.)
        const double exact = fabs(props.Mass()) * radius * fabs(angle);
        if (!(fabs(fabs(M3DVolume(solid)) - exact) <= 1e-3 * exact)) return nil;
        M3DCoilEmitHistory(history, rows, solid);
        OCCTShape *out = [OCCTShape new];
        out->_shape = solid;
        return out;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)mirroredShape:(OCCTShape *)shape
                              originX:(double)ox
                              originY:(double)oy
                              originZ:(double)oz
                              normalX:(double)nx
                              normalY:(double)ny
                              normalZ:(double)nz {
    if (shape == nil) return nil;
    const double len = sqrt(nx * nx + ny * ny + nz * nz);
    if (!(len > 1e-12)) return nil;
    try {
        // gp_Ax2's main direction is the plane NORMAL; SetMirror reflects in
        // the plane that system spans, which is what a mirror feature means.
        gp_Ax2 ax(gp_Pnt(ox, oy, oz), gp_Dir(nx / len, ny / len, nz / len));
        gp_Trsf t;
        t.SetMirror(ax);
        TopoDS_Shape out = BRepBuilderAPI_Transform(shape->_shape, t, Standard_True).Shape();
        if (out.IsNull()) return nil;
        OCCTShape *result = [OCCTShape new];
        result->_shape = out;
        return result;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)nonUniformlyScaledShape:(OCCTShape *)shape
                                         originX:(double)ox
                                         originY:(double)oy
                                         originZ:(double)oz
                                          scaleX:(double)sx
                                          scaleY:(double)sy
                                          scaleZ:(double)sz {
    if (shape == nil) return nil;
    if (!(sx > 1e-6 && sy > 1e-6 && sz > 1e-6)) return nil;
    try {
        gp_GTrsf g;
        g.SetValue(1, 1, sx);
        g.SetValue(2, 2, sy);
        g.SetValue(3, 3, sz);
        g.SetValue(1, 4, ox * (1.0 - sx));
        g.SetValue(2, 4, oy * (1.0 - sy));
        g.SetValue(3, 4, oz * (1.0 - sz));
        BRepBuilderAPI_GTransform xform(shape->_shape, g, Standard_True);
        if (!xform.IsDone()) return nil;
        TopoDS_Shape out = xform.Shape();
        if (out.IsNull()) return nil;
        M3DHealAndValidate(out);
        OCCTShape *result = [OCCTShape new];
        result->_shape = out;
        return result;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)transformedShape:(OCCTShape *)shape
                                  matrix:(NSData *)transform {
    if (shape == nil || transform.length < 12 * sizeof(double)) return nil;
    try {
        const double *m = (const double *)transform.bytes;  // row-major 3x4
        gp_Trsf t;
        t.SetValues(m[0], m[1], m[2],  m[3],
                    m[4], m[5], m[6],  m[7],
                    m[8], m[9], m[10], m[11]);
        TopoDS_Shape moved = BRepBuilderAPI_Transform(shape->_shape, t, Standard_True).Shape();
        if (moved.IsNull()) return nil;
        OCCTShape *out = [OCCTShape new];
        out->_shape = moved;
        return out;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)deepCopiedShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return nil;
    try {
        // Private geometry (ShapeFix/SameParameter edit it in place) but the
        // immutable triangulation handles are shared, so only new or modified
        // faces are re-meshed after an op.
        Handle(M3DShareMeshCopyModification) mod = new M3DShareMeshCopyModification(/*copyGeom*/ true);
        BRepTools_Modifier copier(shape->_shape, mod);
        if (!copier.IsDone() || copier.ModifiedShape(shape->_shape).IsNull()) return nil;
        M3DFaceMeshAliasCopiedSurfaces(mod->copiedSurfaces());
        OCCTShape *out = [OCCTShape new];
        out->_shape = copier.ModifiedShape(shape->_shape);
        return out;
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)unifiedShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return nil;
    const TopoDS_Shape result = M3DUnified(shape->_shape);
    if (result.IsNull()) return nil;
    OCCTShape *out = [OCCTShape new];
    out->_shape = result;
    return out;
}

// MARK: - Kernel-history ancestry (docs/TOPO_NAMING_HISTORY_DESIGN.md step 1)

// One (input sub-shape → builder-output shape) history edge, held with the
// live TopoDS target until the unify/heal hops decide what it maps to in the
// FINAL shape. Mined reliability facts baked in below (from FreeCAD's Mapper
// catalog, re-derived — see the playbook's licensing rules):
//   - Modified()/Generated() THROW on sub-shapes some builders don't know;
//     a throw means "no history", never an error.
//   - Builders can report a HIGHER-level result ("this face generated the
//     whole solid"); demote to faces instead of trusting it.
//   - History can name phantoms that never reach the result; every emitted
//     row is checked against the final face map first.
struct M3DHistEdge {
    TopoDS_Shape target;
    int32_t ordinal;
    int32_t kind;      // 0 = face, 1 = edge (of the input)
    int32_t subIndex;  // 1-based in that input's map of `kind`
    int32_t relation;  // 1 = modified, 2 = generated
};

static const size_t kM3DMaxHistoryRows = 4096;

// Harvest a maker's own history while it is still alive. Works for ANY
// BRepBuilderAPI_MakeShape descendant — booleans, blends, thick-solid,
// defeaturing — which is what lets every modifier op reuse one collector.
static void M3DCollectMakerHistory(BRepBuilderAPI_MakeShape &builder,
                                    const std::vector<TopoDS_Shape> &inputs,
                                    std::vector<M3DHistEdge> &edges) {
    for (int32_t ordinal = 0; ordinal < (int32_t)inputs.size(); ++ordinal) {
        const struct { TopAbs_ShapeEnum type; int32_t kind; } kinds[] = {
            {TopAbs_FACE, 0}, {TopAbs_EDGE, 1}};
        for (const auto &k : kinds) {
            TopTools_IndexedMapOfShape map;
            TopExp::MapShapes(inputs[(size_t)ordinal], k.type, map);
            for (Standard_Integer i = 1; i <= map.Extent(); ++i) {
                const TopoDS_Shape &sub = map(i);
                for (int32_t relation : {1, 2}) {
                    try {
                        const TopTools_ListOfShape &list = relation == 1
                            ? builder.Modified(sub) : builder.Generated(sub);
                        for (TopTools_ListIteratorOfListOfShape it(list);
                             it.More(); it.Next()) {
                            edges.push_back({it.Value(), ordinal, k.kind,
                                             (int32_t)i, relation});
                        }
                    } catch (...) {
                        // "No history for this sub-shape", reported loudly.
                    }
                }
            }
        }
    }
}

// Compose builder edges across the unify hop, validate every row against the
// FINAL shape, add same-face survivals, and pack the result.
static void M3DFillHistory(OCCTShapeHistory *history,
                            const std::vector<M3DHistEdge> &edges,
                            const std::vector<TopoDS_Shape> &inputs,
                            const Handle(BRepTools_History) &unifyHistory,
                            const TopoDS_Shape &finalShape,
                            BOOL truncatedByHeal,
                            const TopTools_DataMapOfShapeShape *copied = nullptr) {
    TopTools_IndexedMapOfShape finalFaces;
    TopExp::MapShapes(finalShape, TopAbs_FACE, finalFaces);
    // A builder-result face as the unify hop saw it: its copy, when the
    // unify ran on a copy (the boolean), else the face itself.
    auto through = [&](const TopoDS_Shape &face) -> TopoDS_Shape {
        return (copied != nullptr && copied->IsBound(face)) ? copied->Find(face) : face;
    };

    std::set<std::array<int32_t, 5>> rowSet;

    // Final face indices an intermediate face maps to: its unify images
    // when the seam merge rewrote it, else the face itself. Empty when the
    // face never reached the final shape — the phantom gate.
    auto finalIndices = [&](const TopoDS_Shape &builderFace) {
        std::vector<int32_t> out;
        const TopoDS_Shape face = through(builderFace);
        if (!unifyHistory.IsNull()) {
            try {
                const TopTools_ListOfShape &images = unifyHistory->Modified(face);
                for (TopTools_ListIteratorOfListOfShape it(images);
                     it.More(); it.Next()) {
                    const int32_t index = finalFaces.FindIndex(it.Value());
                    if (index > 0) out.push_back(index);
                }
            } catch (...) {}
        }
        if (out.empty()) {
            const int32_t index = finalFaces.FindIndex(face);
            if (index > 0) out.push_back(index);
        }
        return out;
    };

    auto emitFace = [&](const TopoDS_Shape &face, const M3DHistEdge &edge,
                        int32_t relation) {
        for (int32_t index : finalIndices(face)) {
            if (rowSet.size() >= kM3DMaxHistoryRows) return;
            rowSet.insert({index, edge.ordinal, edge.kind, edge.subIndex, relation});
        }
    };

    for (const M3DHistEdge &edge : edges) {
        const TopAbs_ShapeEnum type = edge.target.ShapeType();
        if (type == TopAbs_FACE) {
            emitFace(edge.target, edge, edge.relation);
        } else if (type < TopAbs_FACE) {
            // Higher-level report (solid/shell/compound): demote to faces.
            for (TopExp_Explorer ex(edge.target, TopAbs_FACE); ex.More(); ex.Next()) {
                emitFace(ex.Current(), edge, edge.relation);
            }
        }
        // Wire/edge/vertex targets: edge-level ancestry is a later step.
    }

    // Faces the builder never mentions: either they survive untouched
    // (relation 0) or only the unify hop rewrote them (relation 1). Recorded
    // per input FACE so a result face merged from both operands lists both.
    for (int32_t ordinal = 0; ordinal < (int32_t)inputs.size(); ++ordinal) {
        TopTools_IndexedMapOfShape faces;
        TopExp::MapShapes(inputs[(size_t)ordinal], TopAbs_FACE, faces);
        for (Standard_Integer i = 1; i <= faces.Extent(); ++i) {
            const TopoDS_Shape face = through(faces(i));
            const int32_t direct = finalFaces.FindIndex(face);
            if (direct > 0 && rowSet.size() < kM3DMaxHistoryRows) {
                rowSet.insert({direct, ordinal, 0, (int32_t)i, 0});
                continue;
            }
            if (unifyHistory.IsNull()) continue;
            try {
                const TopTools_ListOfShape &images = unifyHistory->Modified(face);
                for (TopTools_ListIteratorOfListOfShape it(images);
                     it.More(); it.Next()) {
                    const int32_t index = finalFaces.FindIndex(it.Value());
                    if (index > 0 && rowSet.size() < kM3DMaxHistoryRows) {
                        rowSet.insert({index, ordinal, 0, (int32_t)i, 1});
                    }
                }
            } catch (...) {}
        }
    }

    std::vector<int32_t> packed;
    packed.reserve(rowSet.size() * 5);
    for (const auto &row : rowSet) {
        packed.insert(packed.end(), row.begin(), row.end());
    }
    history.rowCount = (NSInteger)rowSet.size();
    history.rows = [NSData dataWithBytes:packed.data()
                                  length:packed.size() * sizeof(int32_t)];
    history.truncatedByHeal = truncatedByHeal;
}

// Defined with the blend machinery below; declared here because the
// single-input modifier ops (defeaturing, shell) sit between the two.
static void M3DFillModifierHistory(OCCTShapeHistory *history,
                                    BRepBuilderAPI_MakeShape &maker,
                                    const TopoDS_Shape &input,
                                    const TopoDS_Shape &finalShape);

// Same-domain unification, exposing the unifier's own history for the
// ancestry composition above. Mirrors M3DUnified (which stays the plain
// path); returns the input on any failure, with a null history.
static TopoDS_Shape M3DUnifiedWithHistory(const TopoDS_Shape &shape,
                                           Handle(BRepTools_History) &outHistory,
                                           const TopTools_MapOfShape *keep = nullptr) {
    try {
        ShapeUpgrade_UnifySameDomain unifier(
            shape, Standard_True, Standard_True, Standard_False);
        if (keep != nullptr && !keep->IsEmpty()) unifier.KeepShapes(*keep);
        unifier.Build();
        const TopoDS_Shape result = unifier.Shape();
        if (result.IsNull()) return shape;
        outHistory = unifier.History();
        return result;
    } catch (...) {
        return shape;
    }
}

// Edges of `shape` where two faces in the same plane meet: the seams an
// Imprint Edge leaves (spec §4.17), which nothing but an imprint creates on
// a unified solid. The same-domain merge after a boolean would erase every
// one of them as a side effect — pulling one imprinted region up must not
// un-imprint the rest — so the boolean keeps the target's seams.
static std::vector<TopoDS_Shape> M3DCoplanarSeams(const TopoDS_Shape &shape) {
    std::vector<TopoDS_Shape> seams;
    TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;
    TopExp::MapShapesAndAncestors(shape, TopAbs_EDGE, TopAbs_FACE, edgeFaces);
    for (Standard_Integer i = 1; i <= edgeFaces.Extent(); ++i) {
        const TopTools_ListOfShape &faces = edgeFaces(i);
        if (faces.Extent() != 2) continue;
        const TopoDS_Face a = TopoDS::Face(faces.First()), b = TopoDS::Face(faces.Last());
        if (a.IsSame(b)) continue;  // a periodic face's own seam
        BRepAdaptor_Surface sa(a, Standard_False), sb(b, Standard_False);
        if (sa.GetType() != GeomAbs_Plane || sb.GetType() != GeomAbs_Plane) continue;
        const gp_Pln pa = sa.Plane(), pb = sb.Plane();
        gp_Dir na = pa.Axis().Direction(), nb = pb.Axis().Direction();
        if (a.Orientation() == TopAbs_REVERSED) na.Reverse();
        if (b.Orientation() == TopAbs_REVERSED) nb.Reverse();
        if (na.Dot(nb) < 1.0 - 1e-9 || pb.Distance(pa.Location()) > 1e-6) continue;
        seams.push_back(edgeFaces.FindKey(i));
    }
    return seams;
}

#if DEBUG
bool gM3DBooleanUnmergedFallback = true;
bool gM3DBooleanValidCache = true;
std::atomic<bool> gM3DOffsetLocalPrismEnabled{true};
std::atomic<int64_t> gM3DOffsetLocalPrismHits{0};
std::atomic<bool> gM3DOffsetPreferLocalIntersection{true};
#else
static constexpr bool gM3DBooleanValidCache = true;
#endif

+ (nullable OCCTShape *)booleanOfShape:(OCCTShape *)a
                             withShape:(OCCTShape *)b
                                    op:(NSInteger)op
                                status:(nullable OCCTOpStatus *)status {
    return [self booleanOfShape:a withShape:b op:op status:status history:nil];
}

// Boolean phase timings (benchmark only; docs/KERNEL_SPEED_PLAN.md step 3).
// DEBUG only: in Release the clock is an empty no-op.
// M3DBoolPhase defined in OCCTBridgeInternal.h
#if !DEBUG
struct M3DPhaseClock {
    void lap(M3DBoolPhase) {}
};
#else
std::atomic<int64_t> gM3DBoolPhaseNanos[kBPCount];
std::atomic<int64_t> gM3DBoolInputValidations{0};
struct M3DPhaseClock {
    std::chrono::steady_clock::time_point t = std::chrono::steady_clock::now();
    void lap(M3DBoolPhase p) {
        const auto now = std::chrono::steady_clock::now();
        gM3DBoolPhaseNanos[p].fetch_add(
            std::chrono::duration_cast<std::chrono::nanoseconds>(now - t).count(),
            std::memory_order_relaxed);
        t = now;
    }
};
#endif

+ (nullable OCCTShape *)booleanOfShape:(OCCTShape *)a
                             withShape:(OCCTShape *)b
                                    op:(NSInteger)op
                                status:(nullable OCCTOpStatus *)status
                               history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"missing operand");
    if (a == nil || b == nil) return nil;
    return [self booleanOfShape:a withShapes:@[b] op:op status:status history:history];
}

+ (nullable OCCTShape *)booleanOfShape:(OCCTShape *)a
                            withShapes:(NSArray<OCCTShape *> *)tools
                                    op:(NSInteger)op
                                status:(nullable OCCTOpStatus *)status
                               history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"missing operand");
    if (a == nil || tools == nil || tools.count == 0) return nil;
    if (tools.count > 1 && op == 2) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"multi-tool intersect is not supported");
        return nil;
    }
    M3DValidateForHistoryScope validateForHistory(history != nil);
    try {
        // Garbage in was how "solid ops corrupt": an invalid operand doesn't
        // make the boolean FAIL, it makes the result subtly wrong, and that
        // result becomes a body's source of truth and gets persisted. So
        // check every operand up front (with one healing attempt each) —
        // the same gate FreeCAD's boolean wrapper applies
        // (docs/FREECAD_PLAYBOOK.md B1).
        M3DPhaseClock clock;
        auto validateOperand = [&](OCCTShape *operand, NSString *role, TopoDS_Shape &outShape) -> bool {
            if (operand == nil) {
                M3DSetStatus(status, OCCTOpCodeKernelRefused, @"missing operand");
                return false;
            }
            if (gM3DBooleanValidCache && operand->_knownValid.load(std::memory_order_relaxed)) {
                outShape = operand->_shape;
                return true;
            }
            TopoDS_Shape s = operand->_shape;
            if (!M3DFiniteBounds(s)) {
                M3DSetStatus(status, OCCTOpCodeKernelRefused,
                              @"an operand has empty or non-finite geometry");
                return false;
            }
#if DEBUG
            gM3DBoolInputValidations.fetch_add(1, std::memory_order_relaxed);
#endif
            if (M3DIsValid(s)) {
                operand->_knownValid.store(true, std::memory_order_relaxed);
                outShape = s;
                return true;
            }
            const TopoDS_Shape healed = M3DHealAndValidate(s);
            if (healed.IsNull()) {
                M3DSetStatus(status, OCCTOpCodeKernelRefused,
                              [NSString stringWithFormat:@"the %@ solid is invalid", role]);
                return false;
            }
            outShape = healed;
            return true;
        };

        TopoDS_Shape sa;
        if (!validateOperand(a, @"target", sa)) return nil;
        std::vector<TopoDS_Shape> toolShapes;
        toolShapes.reserve(tools.count);
        for (OCCTShape *toolShape in tools) {
            TopoDS_Shape sb;
            if (!validateOperand(toolShape, @"tool", sb)) return nil;
            toolShapes.push_back(std::move(sb));
        }

        clock.lap(kBPValidate);
        // Fuzzy tolerance scaled to the operands' combined extent — the
        // near-coincident faces two snapped-together bodies meet on need a
        // merge tolerance proportional to the model, and Precision::Confusion
        // alone (1e-7) is far below it. Retry once at 10× before giving up:
        // a bounded ladder, not a loop.
        Bnd_Box bounds;
        BRepBndLib::Add(sa, bounds);
        for (const TopoDS_Shape &sb : toolShapes) {
            BRepBndLib::Add(sb, bounds);
        }
        const double baseFuzzy =
            sqrt(bounds.SquareExtent()) * Precision::Confusion();

        TopTools_ListOfShape args, toolList;
        args.Append(sa);
        for (const TopoDS_Shape &sb : toolShapes) {
            toolList.Append(sb);
        }
        const BOPAlgo_Operation operation =
            op == 0 ? BOPAlgo_FUSE : (op == 1 ? BOPAlgo_CUT : BOPAlgo_COMMON);

        TopoDS_Shape result;
        std::string errorDump;
        bool timedOut = false;
        std::vector<M3DHistEdge> histEdges;
        std::vector<TopoDS_Shape> historyInputs;
        historyInputs.reserve(1 + toolShapes.size());
        historyInputs.push_back(sa);
        historyInputs.insert(historyInputs.end(), toolShapes.begin(), toolShapes.end());
        const std::vector<TopoDS_Shape> seams = M3DCoplanarSeams(sa);
        std::vector<TopoDS_Shape> seamImages;
        for (const double fuzzy : {baseFuzzy, baseFuzzy * 10.0}) {
            BRepAlgoAPI_BooleanOperation builder;
            builder.SetArguments(args);
            builder.SetTools(toolList);
            builder.SetOperation(operation);
            // Non-destructive: never let the builder modify the input
            // TShapes — handles are aliased by undo snapshots.
            builder.SetNonDestructive(Standard_True);
            builder.SetFuzzyValue(fuzzy);
            M3DConfigureBoolean(builder);
            M3DDeadlineProgress *deadline =
                new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
            Handle(Message_ProgressIndicator) progress(deadline);
            builder.Build(progress->Start());
            if (deadline->Fired()) {
                // A hang is not cured by more fuzz — abandon the ladder.
                errorDump = "the operation exceeded the kernel deadline";
                timedOut = true;
                break;
            }
            if (builder.IsDone() && !builder.HasErrors()) {
                result = builder.Shape();
                for (const TopoDS_Shape &seam : seams) {
                    if (builder.IsDeleted(seam)) continue;
                    const TopTools_ListOfShape &images = builder.Modified(seam);
                    if (images.IsEmpty()) { seamImages.push_back(seam); continue; }
                    for (TopTools_ListIteratorOfListOfShape it(images); it.More(); it.Next()) {
                        seamImages.push_back(it.Value());
                    }
                }
                // Harvest ancestry NOW — the builder owns its history and
                // dies with this scope.
                if (history != nil) {
                    M3DCollectMakerHistory(builder, historyInputs, histEdges);
                }
                break;
            }
            std::ostringstream os;
            builder.DumpErrors(os);
            errorDump = os.str();
        }
        clock.lap(kBPBuild);
        if (result.IsNull()) {
            M3DSetStatus(status, timedOut ? OCCTOpCodeTimedOut : OCCTOpCodeKernelRefused,
                          [NSString stringWithFormat:@"boolean failed: %s",
                           errorDump.c_str()]);
            return nil;
        }

        // Normalize: unwrap the compound, merge coplanar seams, validate.
        // Downstream ops (shell, fillet) receive this shape as their input
        // and are only specified for a SOLID — feeding them the raw compound
        // was review finding R4-O3.
        int solidCount = 0;
        const TopoDS_Shape single = M3DExtractSingleSolid(result, solidCount);
        if (solidCount == 0) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the operation leaves no solid");
            return nil;
        }
        // Merge same-domain faces and edges on a COPY of the result.
        // ShapeUpgrade_UnifySameDomain rewrites edges of the shape it is given
        // in place (safe-input mode does not stop it), and a boolean result
        // shares its untouched sub-shapes with the operands: the stored
        // bodies. A reported case (2026-09-17): the Ø6 bore through
        // a boss whose face a window cut had split built valid; the face
        // merge, which merged nothing, left it invalid and the TARGET BODY
        // invalid too, so the heal passed it with a 12.9 mm tolerance and
        // every later cut on the part removed nothing. The copy keeps the
        // render mesh, so untouched faces need no new tessellation.
        const TopoDS_Shape built = solidCount == 1 ? single : result;
        clock.lap(kBPExtract);
        Handle(BRepTools_History) unifyHistory;
        TopTools_DataMapOfShapeShape copied;
        TopoDS_Shape unified;
        BRepTools_Modifier copier(built, new M3DShareMeshCopyModification());
        const TopoDS_Shape copiedBuilt = copier.IsDone() ? copier.ModifiedShape(built) : TopoDS_Shape();
        if (copier.IsDone() && !copiedBuilt.IsNull()) {
            TopTools_MapOfShape keep;
            for (const TopoDS_Shape &seam : seamImages) {
                try {
                    const TopoDS_Shape copy = copier.ModifiedShape(seam);
                    if (!copy.IsNull()) keep.Add(copy);
                } catch (...) {
                    // Not a sub-shape of the copied result: nothing to keep.
                }
            }
            unified = history != nil ? M3DUnifiedWithHistory(copiedBuilt, unifyHistory, &keep)
                                     : M3DUnified(copiedBuilt, &keep);
            if (history != nil) {
                for (TopExp_Explorer ex(built, TopAbs_FACE); ex.More(); ex.Next()) {
                    if (!copied.IsBound(ex.Current())) {
                        copied.Bind(ex.Current(), copier.ModifiedShape(ex.Current()));
                    }
                }
            }
        } else {
            unified = built;
        }
        clock.lap(kBPCopyUnify);
        const bool skipValidation = M3DShouldSkipValidation();
        TopoDS_Shape normalized;
        TopoDS_Shape unmergedFallback;
        if (skipValidation) {
            normalized = unified;
            // Not validated here: keep the unmerged result so commit-time
            // validation can fall back to it (see `ensureValidShape:status:`).
            bool keepFallback = !unified.IsSame(built);
#if DEBUG
            keepFallback = keepFallback && gM3DBooleanUnmergedFallback;
#endif
            if (keepFallback) unmergedFallback = built;
        } else {
            bool unifiedValid = M3DIsValid(unified);
            // When the merge itself broke a valid result (18.19's window cut
            // after its boss: the merged boss face comes out unorientable), keep
            // the result unmerged.
            bool keepUnmerged = !unifiedValid;
#if DEBUG
            keepUnmerged = keepUnmerged && gM3DBooleanUnmergedFallback;
#endif
            if (keepUnmerged && !unified.IsSame(built) && M3DIsValid(built)) {
                unified = built;
                unifiedValid = true;
                unifyHistory.Nullify();
                copied.Clear();
            }
            // Before the heal, which can change sub-shape tolerances in place.
            const double preHealTolerance = M3DMaxTolerance(unified);
            normalized = unifiedValid ? unified : M3DHealAndValidate(unified);
            if (normalized.IsNull()) {
                M3DSetStatus(status, OCCTOpCodeInvalidResult,
                              @"boolean result failed validity checking");
                return nil;
            }
            // A heal that can only pass BRepCheck by loosening the tolerance to
            // part size is not a repair: every later boolean reads the loosened
            // zone as touching and silently does nothing. A reported case
            // (2026-09-16): a window pocket whose floor arc lies on a Ø13 boss,
            // cut after the boss. OCCT gave the coincident R6.5 edge a pcurve
            // 11.5 mm off on the boss face (an invalid result), ShapeFix passed it
            // with a 12.87 mm tolerance and the right volume, and the next four
            // cuts removed nothing, reported ok. Refuse here, at the op that made
            // it. Only a HEALED result: OCCT's boolean can return a valid result
            // with a large tolerance of its own, and later booleans on that are
            // fine (a bent pin, 2.44 mm, where cross-holes
            // near and far from the bend remove exactly the reference volume).
            if (!normalized.IsSame(unified)) {
                double before = std::max(preHealTolerance, M3DMaxTolerance(sa));
                for (const TopoDS_Shape &sb : toolShapes) {
                    before = std::max(before, M3DMaxTolerance(sb));
                }
                double healedTolerance = 0.0;
                if (M3DHealedToleranceTooLoose(normalized, before, healedTolerance)) {
                    M3DSetTooLooseToleranceStatus(status, healedTolerance);
                    return nil;
                }
            }
        }
        clock.lap(kBPValidateResult);
        if (history != nil) {
            // Rows are validated against the shape actually returned, so a
            // heal that rebuilt faces just drops their rows; the flag says
            // coverage may have holes.
            M3DFillHistory(history, histEdges, historyInputs, unifyHistory,
                            normalized, !normalized.IsSame(unified),
                            copied.IsEmpty() ? nullptr : &copied);
        }

        if (solidCount > 1) {
            M3DSetStatus(status, OCCTOpCodeMultiSolid, nil);
            if (status != nil) status.solidCount = solidCount;
        } else {
            M3DSetStatus(status, OCCTOpCodeOK, nil);
        }
        clock.lap(kBPHistory);
        return skipValidation
            ? M3DNoteToleranceInputs(M3DWrapUncheckedShape(normalized, unmergedFallback), {&sa}, &toolShapes)
            : M3DWrapValidShape(normalized);
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

/// Faces the user actually picked: for EACH picked point, the single NEAREST
/// face (when within `tolerance`). Same rationale as `M3DNearestEdges` — at
/// 2% of the body diagonal, the old all-within-tolerance rule opened or
/// deleted the face on the OPPOSITE side of a thin plate.
///
/// Distance is the EXACT distance to the trimmed face
/// (`BRepExtrema_DistShapeShape`), not to samples on the surface's UV
/// bounding box. The old 5×5 UV grid measured the un-trimmed surface, so a
/// pick at the centroid of a triangular face could land 10+ mm from every
/// sample and be rejected, while a point under an overhanging face's UV box
/// could match a face it isn't even on (review finding R4-O2, closed here —
/// docs/FREECAD_PLAYBOOK.md FT1).
static std::set<Standard_Integer> M3DNearestFaces(
    const TopTools_IndexedMapOfShape &faceMap,
    const double *pts, NSUInteger count, double tolerance
) {
    std::vector<double> bestDistance(count, std::numeric_limits<double>::max());
    std::vector<Standard_Integer> bestFace(count, 0);

    for (NSUInteger k = 0; k < count; ++k) {
        const TopoDS_Shape vertex = BRepBuilderAPI_MakeVertex(
            gp_Pnt(pts[3*k], pts[3*k+1], pts[3*k+2])).Shape();
        for (Standard_Integer i = 1; i <= faceMap.Extent(); ++i) {
            try {
                BRepExtrema_DistShapeShape dist(vertex, faceMap(i));
                if (!dist.IsDone() || dist.NbSolution() == 0) continue;
                const double d = dist.Value();
                if (d < bestDistance[k]) { bestDistance[k] = d; bestFace[k] = i; }
            } catch (...) {
                continue;  // an unmeasurable face simply can't win the pick
            }
        }
    }

    std::set<Standard_Integer> chosen;
    for (NSUInteger k = 0; k < count; ++k) {
        if (bestFace[k] != 0 && bestDistance[k] <= tolerance) {
            chosen.insert(bestFace[k]);
        }
    }
    return chosen;
}

+ (nullable OCCTShape *)defeaturedShape:(OCCTShape *)shape
                                 atWorldPoints:(NSData *)worldPoints
                                     tolerance:(double)tolerance
                                        status:(nullable OCCTOpStatus *)status {
    return [self defeaturedShape:shape atWorldPoints:worldPoints
                       tolerance:tolerance status:status history:nil];
}

+ (nullable OCCTShape *)defeaturedShape:(OCCTShape *)shape
                          atWorldPoints:(NSData *)worldPoints
                              tolerance:(double)tolerance
                                 status:(nullable OCCTOpStatus *)status
                                history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil) return nil;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) return nil;
    const double *pts = (const double *)worldPoints.bytes;

    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
        TopTools_ListOfShape toRemove;
        for (Standard_Integer i : M3DNearestFaces(faceMap, pts, count, tolerance)) {
            toRemove.Append(TopoDS::Face(faceMap(i)));
        }
        if (toRemove.IsEmpty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"no face within tolerance of the pick");
            return nil;
        }

        BRepAlgoAPI_Defeaturing defeat;
        defeat.SetShape(shape->_shape);
        defeat.AddFacesToRemove(toRemove);
        M3DDeadlineProgress *deadline =
            new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
        Handle(Message_ProgressIndicator) progress(deadline);
        defeat.Build(progress->Start());
        if (deadline->Fired()) {
            M3DSetStatus(status, OCCTOpCodeTimedOut,
                          @"the operation exceeded the kernel deadline");
            return nil;
        }
        if (!defeat.IsDone() || defeat.HasErrors()) {
            std::ostringstream os;
            defeat.DumpErrors(os);
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          [NSString stringWithFormat:
                           @"the solid can't be healed without these faces: %s",
                           os.str().c_str()]);
            return nil;
        }
        const TopoDS_Shape valid = M3DHealAndValidate(defeat.Shape());
        if (valid.IsNull()) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult,
                          @"the healed solid failed validity checking");
            return nil;
        }

        M3DSetStatus(status, OCCTOpCodeOK, nil);
        // Ancestry: OCCT's Defeaturing DOES report history — FreeCAD drops
        // it and loses all names at every delete-face; we keep it (step 5).
        if (history != nil) {
            M3DFillModifierHistory(history, defeat, shape->_shape, valid);
        }
        return M3DWrapValidShape(valid);
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

/// Every record of a packed segment list (`SegWire`'s format) as its own
/// edge in the plane z = 0 — unlike `SegWire`, the curves need not connect:
/// an imprint's sketch is any set of lines, arcs and splines.
static bool M3DSegEdges(NSData *segs, std::vector<TopoDS_Edge> &out) {
    const double *p = (const double *)segs.bytes;
    const NSUInteger total = segs.length / sizeof(double);
    NSUInteger i = 0;
    while (i < total) {
        const double kind = p[i];
        if (kind < 1.5) {
            if (i + 7 > total) return false;
            const double *e = p + i;
            i += 7;
            gp_Pnt a(e[1], e[2], 0), b(e[3], e[4], 0);
            if (a.IsEqual(b, 1e-9)) continue;
            if (e[0] > 0.5) {
                GC_MakeArcOfCircle mk(a, gp_Pnt(e[5], e[6], 0), b);
                if (mk.IsDone()) {
                    BRepBuilderAPI_MakeEdge me(mk.Value());
                    if (me.IsDone()) { out.push_back(me.Edge()); continue; }
                }
            }
            BRepBuilderAPI_MakeEdge me(a, b);
            if (me.IsDone()) out.push_back(me.Edge());
        } else {
            if (i + 2 > total) return false;
            const NSUInteger count = (NSUInteger)p[i + 1];
            const bool exact = kind > 3.5;
            const NSUInteger length = exact ? 2 + count + 2 * (3 * count + 1) : 2 + 2 * count;
            if (i + length > total) return false;
            TopoDS_Edge edge;
            const bool built = exact
                ? M3DBezierChainEdge(p + i + 2, p + i + 2 + count, count, 0.0, edge)
                : M3DSplineEdge(p + i + 2, count, kind > 2.5, 0.0, edge);
            if (built) out.push_back(edge);
            i += length;
        }
    }
    return true;
}

+ (nullable OCCTShape *)imprintedShape:(OCCTShape *)shape
                              segments:(NSData *)segments
                                 basis:(OCCTPlaneBasis *)basis
                             tolerance:(double)tolerance
                                status:(nullable OCCTOpStatus *)status
                               history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || segments.length == 0 || basis == nil) return nil;
    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        std::vector<TopoDS_Edge> local;
        if (!M3DSegEdges(segments, local) || local.empty()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused, @"imprint: no usable curves");
            return nil;
        }
        const gp_Trsf toWorld = M3DBasisTransform(basis);
        TopTools_ListOfShape tools;
        for (const TopoDS_Edge &edge : local) {
            BRepBuilderAPI_Transform moved(edge, toWorld, Standard_True);
            if (moved.IsDone()) tools.Append(moved.Shape());
        }
        TopTools_ListOfShape args;
        args.Append(shape->_shape);

        // General Fuse splits every face an edge lies IN along that edge; a
        // curve that only touches or misses a face leaves it alone. The tool
        // edges themselves are not part of a Splitter's result.
        BRepAlgoAPI_Splitter splitter;
        splitter.SetArguments(args);
        splitter.SetTools(tools);
        splitter.SetNonDestructive(Standard_True);
        splitter.SetFuzzyValue(std::max(tolerance, Precision::Confusion()));
        M3DDeadlineProgress *deadline = new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
        Handle(Message_ProgressIndicator) progress(deadline);
        splitter.Build(progress->Start());
        if (deadline->Fired()) {
            M3DSetStatus(status, OCCTOpCodeTimedOut,
                          @"the operation exceeded the kernel deadline");
            return nil;
        }
        if (!splitter.IsDone() || splitter.HasErrors()) {
            std::ostringstream os;
            splitter.DumpErrors(os);
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          [NSString stringWithFormat:@"imprint failed: %s", os.str().c_str()]);
            return nil;
        }
        int solidCount = 0;
        const TopoDS_Shape single = M3DExtractSingleSolid(splitter.Shape(), solidCount);
        if (solidCount != 1) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused, @"imprint: the result is not one solid");
            return nil;
        }
        TopTools_IndexedMapOfShape before, after;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, before);
        TopExp::MapShapes(single, TopAbs_FACE, after);
        if (after.Extent() <= before.Extent()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"imprint: no curve divides a face of the body");
            return nil;
        }
        if (!M3DIsValid(single)) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult,
                          @"imprint: the split solid failed validity checking");
            return nil;
        }
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        if (history != nil) {
            M3DFillModifierHistory(history, splitter, shape->_shape, single);
        }
        OCCTShape *out = [OCCTShape new];
        out->_shape = single;
        return out;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable NSData *)splineEdgePolesForPoints:(NSData *)xy closed:(BOOL)closed {
    const NSUInteger count = xy.length / (2 * sizeof(double));
    TopoDS_Edge edge;
    if (!M3DSplineEdge((const double *)xy.bytes, count, closed, 0.0, edge)) return nil;
    Standard_Real first = 0, last = 0;
    Handle(Geom_Curve) curve = BRep_Tool::Curve(edge, first, last);
    Handle(Geom_BSplineCurve) bspline = Handle(Geom_BSplineCurve)::DownCast(curve);
    if (bspline.IsNull()) return nil;
    // The edge's curve keeps C1 joints (multiplicity 2); the Swift
    // conversion is the Bézier chain. Same curve — raise the joints back to
    // full multiplicity on a copy and the poles ARE the Bézier control points.
    Handle(Geom_BSplineCurve) bezier = Handle(Geom_BSplineCurve)::DownCast(bspline->Copy());
    for (Standard_Integer k = 2; k < bezier->NbKnots(); ++k) {
        try { bezier->IncreaseMultiplicity(k, bezier->Degree()); } catch (...) {}
    }
    const TColgp_Array1OfPnt &poles = bezier->Poles();
    NSMutableData *out = [NSMutableData dataWithCapacity:poles.Length() * 2 * sizeof(double)];
    for (Standard_Integer i = poles.Lower(); i <= poles.Upper(); ++i) {
        double v[2] = { poles.Value(i).X(), poles.Value(i).Y() };
        [out appendBytes:v length:sizeof(v)];
    }
    return out;
}

+ (OCCTFaceTypeCounts *)faceTypeCountsOfShape:(OCCTShape *)shape {
    NSInteger planar = 0, cyl = 0, other = 0;
    if (shape != nil) {
        try {
            for (TopExp_Explorer ex(shape->_shape, TopAbs_FACE); ex.More(); ex.Next()) {
                BRepAdaptor_Surface surf(TopoDS::Face(ex.Current()));
                switch (surf.GetType()) {
                    case GeomAbs_Plane: planar++; break;
                    case GeomAbs_Cylinder: cyl++; break;
                    default: other++; break;
                }
            }
        } catch (...) {
            // Same exception barrier as TessellateShape: a corrupt shape
            // (e.g. deserialized from a newer OCCT) must not crash the app.
            planar = 0; cyl = 0; other = 0;
        }
    }
    OCCTFaceTypeCounts *counts = [OCCTFaceTypeCounts new];
    counts->_planar = planar;
    counts->_cylindrical = cyl;
    counts->_other = other;
    return counts;
}

/// Edges the user actually picked: for EACH picked point, the single NEAREST
/// edge (when it is within `tolerance`), rather than every edge that happens
/// to fall inside the tolerance ball.
///
/// The all-within-tolerance rule was a real defect: tolerance is 1–2% of the
/// body's AABB diagonal, so on an ordinary 100×100×1 mm plate it is 1.4–2.8 mm
/// against a 1 mm thickness — picking one rim also rounded the rim on the
/// opposite face (2026-08-25 review round 4). Nearest-wins keeps a
/// tessellated rim working (its many midpoints all resolve to the same OCCT
/// edge) while making the pick unambiguous on thin parts.
static std::set<Standard_Integer> M3DNearestEdges(
    const TopTools_IndexedMapOfShape &edgeMap,
    const double *pts, NSUInteger count, double tolerance
) {
    std::vector<double> bestDistance(count, std::numeric_limits<double>::max());
    std::vector<Standard_Integer> bestEdge(count, 0);

    for (Standard_Integer i = 1; i <= edgeMap.Extent(); ++i) {
        const TopoDS_Edge edge = TopoDS::Edge(edgeMap(i));
        if (BRep_Tool::Degenerated(edge)) continue;

        BRepAdaptor_Curve curve(edge);
        const double first = curve.FirstParameter();
        const double last = curve.LastParameter();

        // The TRUE distance to the curve, by projection — not the distance to
        // the nearest of a handful of samples.
        //
        // This used to sample 16 points along the parameter range, which is
        // ample for a straight edge and badly wrong for a circle: on a Ø10 rim
        // the samples sit ~2 mm apart, so a point ON the rim can measure up to
        // ~1 mm from the nearest one. Tolerance is 1% of the body diagonal —
        // 0.185 mm there — so most taps on a cylinder's rim were rejected as
        // "no edge near here" and the fillet silently did nothing. Measured:
        // of the first 8 rim segments only 2 resolved; at a 1 mm tolerance 7
        // did, which is the sampling gap showing through.
        Standard_Real curveFirst = 0, curveLast = 0;
        Handle(Geom_Curve) geom = BRep_Tool::Curve(edge, curveFirst, curveLast);
        for (NSUInteger k = 0; k < count; ++k) {
            const gp_Pnt target(pts[3*k], pts[3*k+1], pts[3*k+2]);
            // Endpoints first: a projection can legitimately find nothing when
            // the nearest point on the trimmed curve is an end.
            double d = std::min(curve.Value(first).Distance(target),
                                curve.Value(last).Distance(target));
            if (!geom.IsNull()) {
                try {
                    GeomAPI_ProjectPointOnCurve proj(target, geom, curveFirst, curveLast);
                    if (proj.NbPoints() > 0) d = std::min(d, (double)proj.LowerDistance());
                } catch (...) {
                    // Fall back to the endpoint distance already computed.
                }
            }
            if (d < bestDistance[k]) { bestDistance[k] = d; bestEdge[k] = i; }
        }
    }

    std::set<Standard_Integer> chosen;
    for (NSUInteger k = 0; k < count; ++k) {
        if (bestEdge[k] != 0 && bestDistance[k] <= tolerance) {
            chosen.insert(bestEdge[k]);
        }
    }
    return chosen;
}

// Keep only the edges a blend can actually be built on. Policy re-derived
// from PartDesign's dress-up edge filter (docs/FREECAD_PLAYBOOK.md F2): an
// edge must join exactly two DISTINCT faces (a seam — the vertical closure of
// a cylinder wall — has the same face on both sides and nothing to blend; a
// free edge has one), must not be degenerate (an apex "edge" has zero
// length), and must meet its faces with only C0 continuity — ChFi3d picks up
// tangent-continuous neighbours by chain propagation on its own, and adding
// one explicitly is a failure mode, not a request it honours. Handing ChFi3d
// an edge that violates any of these is how the SIGTRAP-in-`Polygon.clip`
// class of crash started upstream of here.
//
// When the filter empties the pick, `reason` gets the first rejection so the
// caller can say WHY nothing was blendable.
static std::set<Standard_Integer> M3DBlendableEdges(
    const TopoDS_Shape &shape,
    const TopTools_IndexedMapOfShape &edgeMap,
    const std::set<Standard_Integer> &candidates,
    NSString *__strong *reason,
    const TopTools_IndexedDataMapOfShapeListOfShape *precomputedEdgeFaces = nullptr
) {
    TopTools_IndexedDataMapOfShapeListOfShape localEdgeFaces;
    const TopTools_IndexedDataMapOfShapeListOfShape *edgeFacesPtr = precomputedEdgeFaces;
    if (edgeFacesPtr == nullptr) {
        TopExp::MapShapesAndAncestors(shape, TopAbs_EDGE, TopAbs_FACE, localEdgeFaces);
        edgeFacesPtr = &localEdgeFaces;
    }
    const TopTools_IndexedDataMapOfShapeListOfShape &edgeFaces = *edgeFacesPtr;

    std::set<Standard_Integer> out;
    NSString *why = nil;
    for (Standard_Integer i : candidates) {
        const TopoDS_Edge edge = TopoDS::Edge(edgeMap(i));
        if (BRep_Tool::Degenerated(edge)) {
            if (why == nil) why = @"the picked edge is degenerate";
            continue;
        }
        if (!edgeFaces.Contains(edge)) {
            if (why == nil) why = @"the picked edge is not attached to a face";
            continue;
        }
        const TopTools_ListOfShape &faces = edgeFaces.FindFromKey(edge);
        if (faces.Extent() != 2) {
            if (why == nil) why = @"the picked edge does not join two faces";
            continue;
        }
        const TopoDS_Face f1 = TopoDS::Face(faces.First());
        const TopoDS_Face f2 = TopoDS::Face(faces.Last());
        if (f1.IsSame(f2)) {
            if (why == nil) why = @"the picked edge is a seam, not a boundary";
            continue;
        }
        if (BRep_Tool::Continuity(edge, f1, f2) != GeomAbs_C0) {
            if (why == nil) {
                why = @"the faces already meet smoothly here — "
                      @"blend a neighbouring sharp edge instead";
            }
            continue;
        }
        out.insert(i);
    }
    if (out.empty() && reason != NULL && *reason == nil) *reason = why;
    return out;
}

// Whether a blend builder blended `edge`. Generated() alone is not enough:
// ChFi3d credits a tangent chain's blend faces to some of its edges only, so
// an edge inside a chain can generate nothing and still be blended. Six of
// 18.5A's 22 port-junction edges did, and a valid R5 result was refused as
// "6 of 22 edges can't take this size" (2026-09-16). Such an edge is gone
// from the result with no modified image. A dropped edge is still there,
// and an edge a neighbouring blend only trimmed has a modified image.
static bool M3DEdgeBlended(BRepFilletAPI_LocalOperation &mk,
                            const TopoDS_Shape &edge,
                            const TopTools_IndexedMapOfShape &resultEdges) {
    if (!mk.Generated(edge).IsEmpty()) return true;
    return !resultEdges.Contains(edge) && mk.Modified(edge).IsEmpty();
}

// Shared tail of the fillet and chamfer paths: count the picked edges the
// builder actually blended (M3DEdgeBlended — MakeChamfer has no other
// per-edge success signal), refuse partial builds outright, then
// unwrap/validate the result. Returns nil with `status` filled on any
// failure. `faultyContours` is the fillet builder's own count (-1 when the
// builder doesn't expose one).
static OCCTShape *M3DFinishBlend(BRepFilletAPI_LocalOperation &mk,
                                  const TopTools_IndexedMapOfShape &edgeMap,
                                  const std::set<Standard_Integer> &edges,
                                  NSInteger faultyContours,
                                  OCCTOpStatus *status) {
    const NSInteger requested = (NSInteger)edges.size();
    if (!mk.IsDone() || faultyContours > 0) {
        const NSInteger failed =
            faultyContours > 0 ? faultyContours : requested;
        M3DSetStatus(status, OCCTOpCodePartialResult,
                      @"the size is too large for the local geometry");
        if (status != nil) {
            status.failedCount = failed;
            status.requestedCount = requested;
        }
        return nil;
    }

    // IsDone() with zero faulty contours can STILL mean an edge was quietly
    // dropped: check that every requested edge was blended.
    TopTools_IndexedMapOfShape resultEdges;
    TopExp::MapShapes(mk.Shape(), TopAbs_EDGE, resultEdges);
    NSInteger blended = 0;
    for (Standard_Integer i : edges) {
        if (M3DEdgeBlended(mk, edgeMap(i), resultEdges)) ++blended;
    }
    if (blended < requested) {
        M3DSetStatus(status, OCCTOpCodePartialResult,
                      @"the size is too large for the local geometry");
        if (status != nil) {
            status.failedCount = requested - blended;
            status.requestedCount = requested;
        }
        return nil;
    }

    int solidCount = 0;
    const TopoDS_Shape single = M3DExtractSingleSolid(mk.Shape(), solidCount);
    if (solidCount != 1) {
        M3DSetStatus(status, OCCTOpCodeInvalidResult,
                      @"the blend did not produce a single solid");
        if (status != nil) status.solidCount = solidCount;
        return nil;
    }
    if (M3DShouldSkipValidation()) {
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        return M3DWrapUncheckedShape(single);
    }
    const TopoDS_Shape valid = M3DHealAndValidate(single);
    if (valid.IsNull()) {
        M3DSetStatus(status, OCCTOpCodeInvalidResult,
                      @"the blended solid failed validity checking");
        return nil;
    }
    M3DSetStatus(status, OCCTOpCodeOK, nil);
    return M3DWrapValidShape(valid);
}

// Qualify → build → finish for one validated edge-index set — shared by the
// point-matched entries and the identity-addressed ones, so both make
// IDENTICAL kernel decisions (pre-qualification, per-edge Generated check,
// single-solid, heal-and-validate). MakeChamfer has no NbFaultyContours;
// the per-edge Generated() check in M3DFinishBlend is its signal.
// Post-finish ancestry for a single-input modifier op: harvest the maker's
// history, validate every row against the RETURNED shape (the phantom gate
// again — the finish path may have healed), and pack. Shared by blends,
// shell and defeaturing so they all report identity the same way.
static void M3DFillModifierHistory(OCCTShapeHistory *history,
                                    BRepBuilderAPI_MakeShape &maker,
                                    const TopoDS_Shape &input,
                                    const TopoDS_Shape &finalShape) {
    if (history == nil || finalShape.IsNull()) return;
    std::vector<M3DHistEdge> edges;
    const std::vector<TopoDS_Shape> inputs = {input};
    M3DCollectMakerHistory(maker, inputs, edges);
    // The finish paths heal only an invalid result; when they did, rows for
    // rebuilt faces simply fail the final-shape lookup and drop out.
    int solidCount = 0;
    const TopoDS_Shape raw = M3DExtractSingleSolid(maker.Shape(), solidCount);
    const BOOL healed = solidCount == 1 && !finalShape.IsSame(raw);
    M3DFillHistory(history, edges, inputs, Handle(BRepTools_History)(),
                    finalShape, healed);
}

// MitCAD's 0075 true rolling-ball sections can trigger PerformThreeCorner
// failures (Failure_Corner) on near-degenerate 3-way junctions; this scope
// retries once with OCCT 8.0.1's legacy guide-plane sections
// (9001-blendfunc-constrad-legacy-fallback.patch).
struct M3DLegacyBlendScope {
    bool prev;
    M3DLegacyBlendScope() : prev(BlendFunc_ConstRad::LegacySectionMode()) {
        BlendFunc_ConstRad::SetLegacySectionMode(true);
    }
    ~M3DLegacyBlendScope() {
        BlendFunc_ConstRad::SetLegacySectionMode(prev);
    }
};

static OCCTShape *M3DBlendQualifiedEdges(const TopoDS_Shape &shape,
                                           const TopTools_IndexedMapOfShape &edgeMap,
                                           const std::set<Standard_Integer> &qualified,
                                           double amount, bool isFillet,
                                           OCCTOpStatus *status,
                                           OCCTShapeHistory *history) {
    M3DValidateForHistoryScope validateForHistory(history != nil);
    if (isFillet) {
        BRepFilletAPI_MakeFillet mk(shape);
        for (Standard_Integer i : qualified) {
            mk.Add(amount, TopoDS::Edge(edgeMap(i)));
        }
        M3DDeadlineProgress *deadline =
            new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
        Handle(Message_ProgressIndicator) progress(deadline);
        M3D_GUARDED(status, "fillet", mk.Build(progress->Start()));
        if (deadline->Fired()) {
            M3DSetStatus(status, OCCTOpCodeTimedOut,
                          @"the operation exceeded the kernel deadline");
            return nil;
        }
        if (!mk.IsDone() && mk.Failure() == ChFi3d_Builder::Failure_Corner) {
            M3DLegacyBlendScope legacyScope;
            BRepFilletAPI_MakeFillet legacyMk(shape);
            for (Standard_Integer i : qualified) {
                legacyMk.Add(amount, TopoDS::Edge(edgeMap(i)));
            }
            bool legacyThrew = false;
            {
                M3DSignalScope signalScope;
                try {
                    OCC_CATCH_SIGNALS
                    legacyMk.Build(progress->Start());
                } catch (Standard_Failure &) {
                    legacyThrew = true;
                }
            }
            if (deadline->Fired()) {
                M3DSetStatus(status, OCCTOpCodeTimedOut,
                              @"the operation exceeded the kernel deadline");
                return nil;
            }
            if (!legacyThrew) {
                OCCTOpStatus *legacyStatus = [OCCTOpStatus new];
                OCCTShape *legacyOut = M3DFinishBlend(
                    legacyMk, edgeMap, qualified,
                    legacyMk.IsDone() ? legacyMk.NbFaultyContours() : -1,
                    legacyStatus);
                if (legacyOut != nil) {
                    M3DSetStatus(status, OCCTOpCodeOK, nil);
                    M3DFillModifierHistory(history, legacyMk, shape,
                                            legacyOut->_shape);
                    return M3DNoteToleranceInputs(legacyOut, {&shape});
                }
            }
        }
        OCCTShape *out = M3DFinishBlend(mk, edgeMap, qualified,
                                         mk.IsDone() ? mk.NbFaultyContours() : -1,
                                         status);
        if (out != nil) M3DFillModifierHistory(history, mk, shape, out->_shape);
        return M3DNoteToleranceInputs(out, {&shape});
    }
    BRepFilletAPI_MakeChamfer mk(shape);
    for (Standard_Integer i : qualified) {
        // Symmetric chamfer: equal setback on both adjacent faces.
        mk.Add(amount, TopoDS::Edge(edgeMap(i)));
    }
    M3DDeadlineProgress *deadline =
        new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
    Handle(Message_ProgressIndicator) progress(deadline);
    M3D_GUARDED(status, "chamfer", mk.Build(progress->Start()));
    if (deadline->Fired()) {
        M3DSetStatus(status, OCCTOpCodeTimedOut,
                      @"the operation exceeded the kernel deadline");
        return nil;
    }
    OCCTShape *out = M3DFinishBlend(mk, edgeMap, qualified, -1, status);
    if (out != nil) M3DFillModifierHistory(history, mk, shape, out->_shape);
    return M3DNoteToleranceInputs(out, {&shape});
}

static OCCTShape *M3DBlendEdgeSet(const TopoDS_Shape &shape,
                                   const TopTools_IndexedMapOfShape &edgeMap,
                                   const std::set<Standard_Integer> &chosen,
                                   double amount, bool isFillet,
                                   OCCTOpStatus *status,
                                   OCCTShapeHistory *history,
                                   const TopTools_IndexedDataMapOfShapeListOfShape *precomputedEdgeFaces = nullptr) {
    NSString *reason = nil;
    const std::set<Standard_Integer> qualified =
        M3DBlendableEdges(shape, edgeMap, chosen, &reason, precomputedEdgeFaces);
    if (qualified.empty()) {
        M3DSetStatus(status, OCCTOpCodeNoTargetMatched, reason);
        return nil;
    }
    return M3DBlendQualifiedEdges(shape, edgeMap, qualified, amount, isFillet, status, history);
}

// Shared entry for the identity-addressed blends: 1-based edge indices into
// the shape's indexed edge map (the numbering edgeFaceAdjacencyOfShape:
// reports). An out-of-range index fails the WHOLE op — identity addressing
// that silently blended a subset would be worse than failing.
static OCCTShape *M3DBlendByIndices(OCCTShape *shape, NSData *edgeIndices,
                                     double amount, bool isFillet,
                                     OCCTOpStatus *status,
                                     OCCTShapeHistory *history) {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || amount <= 0.0) return nil;
    const NSUInteger count = edgeIndices.length / sizeof(int32_t);
    if (count == 0) return nil;
    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopTools_IndexedMapOfShape &edgeMap = M3DCachedEdgeMap(shape);
        const int32_t *indices = (const int32_t *)edgeIndices.bytes;
        std::set<Standard_Integer> chosen;
        for (NSUInteger i = 0; i < count; ++i) {
            if (indices[i] < 1 || indices[i] > edgeMap.Extent()) {
                M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                              @"an edge index is out of range for this body");
                return nil;
            }
            chosen.insert((Standard_Integer)indices[i]);
        }
        return M3DBlendEdgeSet(shape->_shape, edgeMap, chosen,
                                amount, isFillet, status, history,
                                &M3DCachedEdgeFaces(shape));
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTBlendPlan *)prepareBlendPlanForShape:(OCCTShape *)shape
                                         edgeIndices:(NSData *)edgeIndices
                                              status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    const NSUInteger count = edgeIndices.length / sizeof(int32_t);
    if (shape == nil || shape->_shape.IsNull() || count == 0) return nil;
    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopTools_IndexedMapOfShape &edgeMap = M3DCachedEdgeMap(shape);
        const int32_t *indices = (const int32_t *)edgeIndices.bytes;
        std::set<Standard_Integer> chosen;
        for (NSUInteger i = 0; i < count; ++i) {
            if (indices[i] < 1 || indices[i] > edgeMap.Extent()) {
                M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                              @"an edge index is out of range for this body");
                return nil;
            }
            chosen.insert((Standard_Integer)indices[i]);
        }
        NSString *reason = nil;
        const std::set<Standard_Integer> qualified =
            M3DBlendableEdges(shape->_shape, edgeMap, chosen, &reason,
                              &M3DCachedEdgeFaces(shape));
        if (qualified.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched, reason);
            return nil;
        }
#if DEBUG
        gM3DDebugDragPlanBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        OCCTBlendPlan *plan = [OCCTBlendPlan new];
        plan->_shape = shape;
        plan->_qualified = qualified;
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        return plan;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTBlendPlan *)prepareBlendPlanForShape:(OCCTShape *)shape
                                       atWorldPoints:(NSData *)worldPoints
                                           tolerance:(double)tolerance
                                              status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (shape == nil || shape->_shape.IsNull() || count == 0) return nil;
    const double *pts = (const double *)worldPoints.bytes;
    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopTools_IndexedMapOfShape &edgeMap = M3DCachedEdgeMap(shape);
        if (edgeMap.Extent() == 0) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"the body has no edges");
            return nil;
        }
        const std::set<Standard_Integer> chosen =
            M3DNearestEdges(edgeMap, pts, count, tolerance);
        if (chosen.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"no edge within tolerance of the pick");
            return nil;
        }
        NSString *reason = nil;
        const std::set<Standard_Integer> qualified =
            M3DBlendableEdges(shape->_shape, edgeMap, chosen, &reason,
                              &M3DCachedEdgeFaces(shape));
        if (qualified.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched, reason);
            return nil;
        }
#if DEBUG
        gM3DDebugDragPlanBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        OCCTBlendPlan *plan = [OCCTBlendPlan new];
        plan->_shape = shape;
        plan->_qualified = qualified;
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        return plan;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTShape *)blendedShapeWithPlan:(OCCTBlendPlan *)plan
                                      amount:(double)amount
                                    isFillet:(BOOL)isFillet
                                      status:(nullable OCCTOpStatus *)status
                                     history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (plan == nil || plan->_shape == nil || !std::isfinite(amount) || amount <= 0.0) return nil;
    try {
        return M3DBlendQualifiedEdges(plan->_shape->_shape, M3DCachedEdgeMap(plan->_shape),
                                      plan->_qualified, amount, isFillet == YES, status, history);
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTShape *)filletedShape:(OCCTShape *)shape
                          edgeIndices:(NSData *)edgeIndices
                               radius:(double)radius
                               status:(nullable OCCTOpStatus *)status
                              history:(nullable OCCTShapeHistory *)history {
    return M3DBlendByIndices(shape, edgeIndices, radius, true, status, history);
}

+ (nullable OCCTShape *)chamferedShape:(OCCTShape *)shape
                           edgeIndices:(NSData *)edgeIndices
                              distance:(double)distance
                                status:(nullable OCCTOpStatus *)status
                               history:(nullable OCCTShapeHistory *)history {
    return M3DBlendByIndices(shape, edgeIndices, distance, false, status, history);
}

/// Whether the face's UV domain is an untrimmed iso-rectangle — one wire,
/// every edge's pcurve running along u or v — and if so its bounds. That is
/// every wall of an extrude or revolve and every unpierced B-spline face;
/// a wall with a hole through it has a curved inner pcurve and fails.
static bool M3DIsoRectangularDomain(const TopoDS_Face &face,
                                     double &u1, double &u2, double &v1, double &v2) {
    int wires = 0;
    for (TopExp_Explorer w(face, TopAbs_WIRE); w.More(); w.Next()) { if (++wires > 1) return false; }
    if (wires == 0) return false;
    for (TopExp_Explorer e(face, TopAbs_EDGE); e.More(); e.Next()) {
        const TopoDS_Edge edge = TopoDS::Edge(e.Current());
        double f = 0.0, l = 0.0;
        Handle(Geom2d_Curve) pc = BRep_Tool::CurveOnSurface(edge, face, f, l);
        if (pc.IsNull()) return false;
        // Sample rather than trust the type: a straight B-spline pcurve counts.
        const gp_Pnt2d a = pc->Value(f), b = pc->Value(l), m = pc->Value(0.5 * (f + l));
        const bool uConst = fabs(a.X() - b.X()) < 1e-9 && fabs(a.X() - m.X()) < 1e-9;
        const bool vConst = fabs(a.Y() - b.Y()) < 1e-9 && fabs(a.Y() - m.Y()) < 1e-9;
        if (!uConst && !vConst) return false;
    }
    BRepTools::UVBounds(face, u1, u2, v1, v2);
    return u2 > u1 + 1e-12 && v2 > v1 + 1e-12;
}

/// Knot values of `curve` (through a trim) inside (lo, hi), for span splitting.
static void M3DCurveKnots(const Handle(Geom_Curve) &curve, double lo, double hi, std::vector<double> &out) {
    Handle(Geom_Curve) basis = curve;
    if (!basis.IsNull() && basis->DynamicType() == STANDARD_TYPE(Geom_TrimmedCurve))
        basis = Handle(Geom_TrimmedCurve)::DownCast(basis)->BasisCurve();
    if (basis.IsNull() || basis->DynamicType() != STANDARD_TYPE(Geom_BSplineCurve)) return;
    Handle(Geom_BSplineCurve) bs = Handle(Geom_BSplineCurve)::DownCast(basis);
    for (Standard_Integer i = bs->FirstUKnotIndex(); i <= bs->LastUKnotIndex(); ++i) {
        const double k = bs->Knot(i);
        if (k > lo + 1e-12 && k < hi - 1e-12) out.push_back(k);
    }
}

/// The face's area by 10-point Gauss–Legendre per KNOT SPAN of |∂S/∂u × ∂S/∂v|
/// over its iso-rectangular UV domain — exact to ~1e-10 on B-spline walls,
/// where both `BRepGProp::SurfaceProperties` rules are off (the default by
/// +1.3 %, the adaptive by −4.6 % on a closed-spline extrude, gotcha 23):
/// neither splits at knots, and unlike `VolumePropertiesGK` there is no
/// `IsUseSpan`. Returns a negative number when the face is not iso-rectangular.
double M3DSpanExactArea(const TopoDS_Face &face) {
    double u1, u2, v1, v2;
    if (!M3DIsoRectangularDomain(face, u1, u2, v1, v2)) return -1.0;
    TopLoc_Location loc;
    Handle(Geom_Surface) S = BRep_Tool::Surface(face, loc);      // area is rigid-invariant: ignore loc
    if (S.IsNull()) return -1.0;
    Handle(Geom_Surface) base = S;
    if (base->DynamicType() == STANDARD_TYPE(Geom_RectangularTrimmedSurface))
        base = Handle(Geom_RectangularTrimmedSurface)::DownCast(base)->BasisSurface();
    std::vector<double> us = {u1}, vs = {v1};
    std::vector<double> ku, kv;
    if (base->DynamicType() == STANDARD_TYPE(Geom_BSplineSurface)) {
        Handle(Geom_BSplineSurface) bs = Handle(Geom_BSplineSurface)::DownCast(base);
        for (Standard_Integer i = bs->FirstUKnotIndex(); i <= bs->LastUKnotIndex(); ++i) {
            const double k = bs->UKnot(i); if (k > u1 + 1e-12 && k < u2 - 1e-12) ku.push_back(k);
        }
        for (Standard_Integer i = bs->FirstVKnotIndex(); i <= bs->LastVKnotIndex(); ++i) {
            const double k = bs->VKnot(i); if (k > v1 + 1e-12 && k < v2 - 1e-12) kv.push_back(k);
        }
    } else if (base->DynamicType() == STANDARD_TYPE(Geom_SurfaceOfLinearExtrusion)) {
        M3DCurveKnots(Handle(Geom_SurfaceOfLinearExtrusion)::DownCast(base)->BasisCurve(), u1, u2, ku);
    } else if (base->DynamicType() == STANDARD_TYPE(Geom_SurfaceOfRevolution)) {
        M3DCurveKnots(Handle(Geom_SurfaceOfRevolution)::DownCast(base)->BasisCurve(), v1, v2, kv);
    }
    std::sort(ku.begin(), ku.end()); std::sort(kv.begin(), kv.end());
    us.insert(us.end(), ku.begin(), ku.end()); us.push_back(u2);
    vs.insert(vs.end(), kv.begin(), kv.end()); vs.push_back(v2);
    // A smooth integrand within a span still wants a few cells per span for
    // long spans (a full circle of revolution is one span of 2π).
    static const double gx[10] = {-0.9739065285171717, -0.8650633666889845, -0.6794095682990244, -0.4333953941292472, -0.1488743389816312,
                                   0.1488743389816312, 0.4333953941292472, 0.6794095682990244, 0.8650633666889845, 0.9739065285171717};
    static const double gw[10] = {0.0666713443086881, 0.1494513491505806, 0.2190863625159820, 0.2692667193099963, 0.2955242247147529,
                                  0.2955242247147529, 0.2692667193099963, 0.2190863625159820, 0.1494513491505806, 0.0666713443086881};
    auto cells = [](std::vector<double> &knots) {
        std::vector<double> out;
        for (size_t i = 0; i + 1 < knots.size(); ++i) {
            const int sub = std::max(1, std::min(8, (int)ceil((knots[i + 1] - knots[i]) / 1.0)));
            for (int s = 0; s <= sub; ++s) {
                if (s == 0 && i > 0) continue;
                out.push_back(knots[i] + (knots[i + 1] - knots[i]) * (double)s / sub);
            }
        }
        return out;
    };
    const std::vector<double> cu = cells(us), cv = cells(vs);
    double area = 0.0;
    gp_Pnt P; gp_Vec dU, dV;
    for (size_t i = 0; i + 1 < cu.size(); ++i) {
        const double ha = 0.5 * (cu[i + 1] - cu[i]), ua = 0.5 * (cu[i + 1] + cu[i]);
        for (size_t j = 0; j + 1 < cv.size(); ++j) {
            const double hb = 0.5 * (cv[j + 1] - cv[j]), vb = 0.5 * (cv[j + 1] + cv[j]);
            double cell = 0.0;
            for (int a = 0; a < 10; ++a) for (int b = 0; b < 10; ++b) {
                S->D1(ua + ha * gx[a], vb + hb * gx[b], P, dU, dV);
                cell += gw[a] * gw[b] * dU.Crossed(dV).Magnitude();
            }
            area += cell * ha * hb;
        }
    }
    return area;
}

+ (nullable NSData *)faceInfoOfShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return nil;
    try {
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
        std::vector<double> rows;
        rows.reserve((size_t)faceMap.Extent() * 10);
        for (Standard_Integer i = 1; i <= faceMap.Extent(); ++i) {
            const TopoDS_Face face = TopoDS::Face(faceMap(i));
            BRepAdaptor_Surface surf(face);
            GProp_GProps props;
            // Face areas are identity signatures, and on a B-spline wall BOTH
            // `BRepGProp::SurfaceProperties` rules are off (gotcha 23: default
            // +1.3 %, adaptive −4.6 % — neither splits at knots). So: a plane
            // takes the adaptive rule (exact to 1e-7 along a spline boundary);
            // an untrimmed iso-rectangular face is integrated per knot span
            // here (`M3DSpanExactArea`); only a trimmed curved face is left
            // to the default rule. Centroids stay the kernel's (a sample
            // point, not a measurement). `testClosedSplineExtrudesToOneSmoothWall`.
            const bool planar = surf.GetType() == GeomAbs_Plane;
            if (planar) {
                BRepGProp::SurfaceProperties(face, props, 1e-7);
            } else {
                BRepGProp::SurfaceProperties(face, props);
            }
            const gp_Pnt centroid = props.CentreOfMass();
            double area = props.Mass();
            if (!planar) {
                const double exact = M3DSpanExactArea(face);
                if (exact > 0.0) area = exact;
            }
            double kind = 2.0, extra = 0.0;
            gp_Dir normal(0.0, 0.0, 1.0);
            if (surf.GetType() == GeomAbs_Plane) {
                kind = 0.0;
                // The OUTWARD normal from the face's own parametrisation with
                // its orientation applied — the normal the volume integral
                // uses. The plane axis flipped by the orientation flag is NOT
                // enough: a face whose location mirrors (a MakeRevol cap)
                // has an axis that already points the other way, and the
                // flag alone reported a revolve's base cap pointing INTO the
                // body, so a FaceRef minted from it never resolved
                // (2026-09-02, a revolved bottle shell).
                Standard_Real u0 = 0, u1 = 0, v0 = 0, v1 = 0;
                BRepTools::UVBounds(face, u0, u1, v0, v1);
                BRepGProp_Face oriented(face);
                gp_Pnt at; gp_Vec nv;
                oriented.Normal((u0 + u1) / 2, (v0 + v1) / 2, at, nv);
                if (nv.Magnitude() > 1e-12) {
                    normal = gp_Dir(nv);
                } else {
                    normal = surf.Plane().Axis().Direction();
                    if (face.Orientation() == TopAbs_REVERSED) normal.Reverse();
                }
                extra = normal.X() * centroid.X() + normal.Y() * centroid.Y()
                      + normal.Z() * centroid.Z();
            } else if (surf.GetType() == GeomAbs_Cylinder) {
                kind = 1.0;
                normal = surf.Cylinder().Axis().Direction();
                extra = surf.Cylinder().Radius();
            }
            const double row[10] = {
                (double)i, kind,
                normal.X(), normal.Y(), normal.Z(),
                centroid.X(), centroid.Y(), centroid.Z(),
                area, extra,
            };
            rows.insert(rows.end(), row, row + 10);
        }
        return [NSData dataWithBytes:rows.data()
                              length:rows.size() * sizeof(double)];
    } catch (...) {
        return nil;
    }
}

+ (nullable NSData *)sectionOfShape:(OCCTShape *)shape
                              plane:(NSData *)plane
                         deflection:(double)deflection {
    if (shape == nil || shape->_shape.IsNull() || plane.length < 6 * sizeof(double)) return nil;
    try {
        const double *p = (const double *)plane.bytes;
        gp_Pln pln(gp_Pnt(p[0], p[1], p[2]), gp_Dir(p[3], p[4], p[5]));
        BRepAlgoAPI_Section section(shape->_shape, pln, Standard_False);
        section.ComputePCurveOn1(Standard_True);
        section.Approximation(Standard_True);
        section.Build();
        if (!section.IsDone()) return nil;
        const double chord = deflection > 0 ? deflection : 0.05;
        std::vector<double> out;
        for (TopExp_Explorer ex(section.Shape(), TopAbs_EDGE); ex.More(); ex.Next()) {
            const TopoDS_Edge edge = TopoDS::Edge(ex.Current());
            BRepAdaptor_Curve curve(edge);
            std::vector<gp_Pnt> pts;
            if (curve.GetType() == GeomAbs_Line) {
                pts.push_back(curve.Value(curve.FirstParameter()));
                pts.push_back(curve.Value(curve.LastParameter()));
            } else {
                GCPnts_UniformDeflection disc(curve, chord, curve.FirstParameter(), curve.LastParameter());
                if (disc.IsDone() && disc.NbPoints() >= 2) {
                    for (Standard_Integer i = 1; i <= disc.NbPoints(); ++i) pts.push_back(disc.Value(i));
                } else {
                    pts.push_back(curve.Value(curve.FirstParameter()));
                    pts.push_back(curve.Value(curve.LastParameter()));
                }
            }
            if (edge.Orientation() == TopAbs_REVERSED) std::reverse(pts.begin(), pts.end());
            out.push_back((double)pts.size());
            for (const gp_Pnt &q : pts) { out.push_back(q.X()); out.push_back(q.Y()); out.push_back(q.Z()); }
        }
        return [NSData dataWithBytes:out.data() length:out.size() * sizeof(double)];
    } catch (...) {
        return nil;
    }
}

+ (nullable NSData *)edgeFaceAdjacencyOfShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return nil;
    try {
        TopTools_IndexedMapOfShape localFaceMap;
        const TopTools_IndexedMapOfShape &faceMap =
            M3DCachedInputSolid(shape).IsSame(shape->_shape)
            ? M3DCachedFaceMap(shape)
            : (TopExp::MapShapes(shape->_shape, TopAbs_FACE, localFaceMap), localFaceMap);
        const TopTools_IndexedMapOfShape &edgeMap = M3DCachedEdgeMap(shape);
        const TopTools_IndexedDataMapOfShapeListOfShape &edgeFaces = M3DCachedEdgeFaces(shape);
        std::vector<int32_t> rows;
        // Keyed explicitly through edgeMap so the numbering here is BY
        // CONSTRUCTION the one every other per-shape query uses — never an
        // assumption about two maps agreeing.
        for (Standard_Integer e = 1; e <= edgeMap.Extent(); ++e) {
            const TopoDS_Shape &edge = edgeMap(e);
            if (!edgeFaces.Contains(edge)) continue;
            std::set<int32_t> faces;
            for (TopTools_ListOfShape::Iterator it(edgeFaces.FindFromKey(edge));
                 it.More(); it.Next()) {
                const int32_t f = (int32_t)faceMap.FindIndex(it.Value());
                if (f > 0) faces.insert(f);
            }
            // Seams and borders have one distinct face (or none) — they
            // carry no PAIR identity and are unaddressable here on purpose:
            // they are also exactly the edges the blend pre-qualifier vetoes.
            if (faces.size() != 2) continue;
            auto it = faces.begin();
            const int32_t a = *it++;
            const int32_t b = *it;
            rows.push_back((int32_t)e);
            rows.push_back(a);
            rows.push_back(b);
        }
        return [NSData dataWithBytes:rows.data()
                              length:rows.size() * sizeof(int32_t)];
    } catch (...) {
        return nil;
    }
}

#if DEBUG
std::atomic<uint64_t> gM3DNearestEdgeIndexCalls{0};
#endif

+ (NSInteger)nearestEdgeIndexOfShape:(OCCTShape *)shape
                            toPointX:(double)x y:(double)y z:(double)z
                           tolerance:(double)tolerance {
    if (shape == nil || shape->_shape.IsNull()) return 0;
#if DEBUG
    gM3DNearestEdgeIndexCalls.fetch_add(1, std::memory_order_relaxed);
#endif
    try {
        TopTools_IndexedMapOfShape edgeMap;
        TopExp::MapShapes(shape->_shape, TopAbs_EDGE, edgeMap);
        if (edgeMap.Extent() == 0) return 0;
        const double pt[3] = {x, y, z};
        const std::set<Standard_Integer> found =
            M3DNearestEdges(edgeMap, pt, 1, tolerance);
        return found.empty() ? 0 : (NSInteger)*found.begin();
    } catch (...) {
        return 0;
    }
}

+ (NSInteger)nearestFaceIndexOfShape:(OCCTShape *)shape
                            toPointX:(double)x y:(double)y z:(double)z
                           tolerance:(double)tolerance {
    if (shape == nil || shape->_shape.IsNull()) return 0;
    try {
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
        if (faceMap.Extent() == 0) return 0;
        const double pt[3] = {x, y, z};
        const std::set<Standard_Integer> found = M3DNearestFaces(faceMap, pt, 1, tolerance);
        return found.empty() ? 0 : (NSInteger)*found.begin();
    } catch (...) {
        return 0;
    }
}

+ (nullable OCCTShape *)extrudedPlanarFaceOfShape:(OCCTShape *)shape
                                         atPointX:(double)x y:(double)y z:(double)z
                                        tolerance:(double)tolerance
                                          normalX:(double)nx y:(double)ny z:(double)nz
                                             zMin:(double)zMin
                                             zMax:(double)zMax {
    if (shape == nil || shape->_shape.IsNull()) return nil;
    if (!std::isfinite(x) || !std::isfinite(y) || !std::isfinite(z)
        || !std::isfinite(tolerance) || tolerance < 0.0) return nil;
    const double height = zMax - zMin;
    if (!std::isfinite(zMin) || !std::isfinite(zMax) || !std::isfinite(height)
        || std::fabs(height) <= 1e-7) return nil;
    gp_Vec dir(nx, ny, nz);
    const double dirMag = dir.Magnitude();
    if (!std::isfinite(dirMag) || dirMag <= 1e-9) return nil;
    dir.Scale(1.0 / dirMag);
    M3DSignalScope signalScope;
    try {
        OCC_CATCH_SIGNALS
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
        if (faceMap.Extent() == 0) return nil;
        const double pt[3] = {x, y, z};
        const std::set<Standard_Integer> found = M3DNearestFaces(faceMap, pt, 1, tolerance);
        if (found.empty()) return nil;
        const TopoDS_Face picked = TopoDS::Face(faceMap(*found.begin()));
        BRepAdaptor_Surface pickedSurf(picked, Standard_False);
        if (pickedSurf.GetType() != GeomAbs_Plane) return nil;
        const gp_Dir planeDir = pickedSurf.Plane().Axis().Direction();
        if (std::fabs(gp_Vec(planeDir).Dot(dir)) <= 0.999) return nil;

        BRepBuilderAPI_Copy copy(picked, Standard_True, Standard_False);
        if (!copy.IsDone() || copy.Shape().IsNull() || copy.Shape().ShapeType() != TopAbs_FACE) return nil;
        TopoDS_Face baseFace = TopoDS::Face(copy.Shape());
        if (std::fabs(zMin) > 1e-12) {
            gp_Trsf shift;
            shift.SetTranslation(dir * zMin);
            BRepBuilderAPI_Transform mover(baseFace, shift, Standard_True);
            if (!mover.IsDone() || mover.Shape().IsNull() || mover.Shape().ShapeType() != TopAbs_FACE) return nil;
            baseFace = TopoDS::Face(mover.Shape());
        }

        BRepPrimAPI_MakePrism prism(baseFace, dir * height, Standard_True);
        if (!prism.IsDone() || prism.Shape().IsNull()) return nil;

        TopExp_Explorer solids(prism.Shape(), TopAbs_SOLID);
        if (!solids.More()) return nil;
        TopoDS_Shape solid = solids.Current();
        solids.Next();
        if (solids.More()) return nil;

        GProp_GProps props;
        BRepGProp::VolumeProperties(solid, props);
        double vol = props.Mass();
        if (!std::isfinite(vol)) return nil;
        if (vol < 0.0) {
            solid.Reverse();
            BRepGProp::VolumeProperties(solid, props);
            vol = props.Mass();
        }
        if (!std::isfinite(vol) || vol <= 1e-9) return nil;

        const bool skipVal = M3DShouldSkipValidation();
        if (!skipVal && !M3DIsValid(solid)) return nil;

        OCCTShape *out = [OCCTShape new];
        out->_shape = solid;
        out->_knownValid.store(!skipVal, std::memory_order_relaxed);
        return out;
    } catch (...) {
        return nil;
    }
}

// Every edge that bounds two faces, as the polyline its face triangulation
// already uses: the same nodes, transformed and cast to float exactly as
// TessellateShape writes render positions, so each segment lands on a mesh
// edge. Seam edges (one face on both sides) and degenerate edges are left
// out: they are artefacts of the parametrisation, not edges anyone sees.
// An edge with no polygon on the triangulation is left out too.
struct M3DEdgeSegmentData {
    std::vector<float> segments;
    std::vector<uint32_t> edgeIndices;
};

static M3DEdgeSegmentData M3DEdgeSegments(const TopoDS_Shape &shape) {
    M3DEdgeSegmentData out;
    // Keyed explicitly through edgeMap so the 1-based edge IDs match
    // edgeFaceAdjacencyOfShape:, nearestEdgeIndexOfShape:, edgeMidpointsOfShape:,
    // and M3DBlendByIndices by construction.
    TopTools_IndexedMapOfShape edgeMap;
    TopExp::MapShapes(shape, TopAbs_EDGE, edgeMap);
    TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;
    TopExp::MapShapesAndAncestors(shape, TopAbs_EDGE, TopAbs_FACE, edgeFaces);
    for (Standard_Integer e = 1; e <= edgeMap.Extent(); ++e) {
        const TopoDS_Edge edge = TopoDS::Edge(edgeMap(e));
        if (BRep_Tool::Degenerated(edge)) continue;
        if (!edgeFaces.Contains(edge)) continue;
        const TopTools_ListOfShape &faces = edgeFaces.FindFromKey(edge);
        TopTools_IndexedMapOfShape distinct;
        for (TopTools_ListIteratorOfListOfShape it(faces); it.More(); it.Next()) distinct.Add(it.Value());
        if (distinct.Extent() < 2) continue;
        const TopoDS_Face face = TopoDS::Face(distinct(1));
        TopLoc_Location loc;
        Handle(Poly_Triangulation) tri = BRep_Tool::Triangulation(face, loc);
        if (tri.IsNull()) continue;
        Handle(Poly_PolygonOnTriangulation) poly = BRep_Tool::PolygonOnTriangulation(edge, tri, loc);
        if (poly.IsNull() || poly->NbNodes() < 2) continue;
        const gp_Trsf trsf = loc.Transformation();
        for (Standard_Integer i = 1; i < poly->NbNodes(); ++i) {
            const gp_Pnt a = tri->Node(poly->Node(i)).Transformed(trsf);
            const gp_Pnt b = tri->Node(poly->Node(i + 1)).Transformed(trsf);
            out.segments.push_back((float)a.X()); out.segments.push_back((float)a.Y()); out.segments.push_back((float)a.Z());
            out.segments.push_back((float)b.X()); out.segments.push_back((float)b.Y()); out.segments.push_back((float)b.Z());
            out.edgeIndices.push_back((uint32_t)e);
        }
    }
    return out;
}

+ (nullable OCCTEdgeSegments *)edgeSegmentsOfShape:(OCCTShape *)shape
                                    angularDeflection:(double)angularDeflection
                                     linearDeflection:(double)linearDeflection
                                               remesh:(BOOL)remesh {
    if (shape == nil || shape->_shape.IsNull()) return nil;
    try {
        TopoDS_Shape target = shape->_shape;
        if (remesh || !M3DHasTriangulation(target)) {
            // A copy without the mesh, tessellated here: the stored shape is
            // never written to, so this may run off the main thread.
            target = M3DWithoutMesh(shape->_shape);
            if (target.IsNull()) return nil;
            OCCTRenderMesh *mesh = TessellateShape(target, linearDeflection, angularDeflection);
            if (mesh.vertexCount == 0) return nil;
        }
        const M3DEdgeSegmentData out = M3DEdgeSegments(target);
        if (out.segments.empty()) return nil;
        NSData *segData = [NSData dataWithBytes:out.segments.data()
                                         length:out.segments.size() * sizeof(float)];
        NSData *idxData = [NSData dataWithBytes:out.edgeIndices.data()
                                         length:out.edgeIndices.size() * sizeof(uint32_t)];
        return [[OCCTEdgeSegments alloc] initWithSegments:segData
                                              edgeIndices:idxData
                                             segmentCount:(NSInteger)out.edgeIndices.size()];
    } catch (...) {
        return nil;
    }
}

+ (nullable NSData *)edgeMidpointsOfShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return nil;
    try {
        TopTools_IndexedMapOfShape edgeMap;
        TopExp::MapShapes(shape->_shape, TopAbs_EDGE, edgeMap);
        std::vector<double> out((size_t)edgeMap.Extent() * 3,
                                std::numeric_limits<double>::quiet_NaN());
        for (Standard_Integer e = 1; e <= edgeMap.Extent(); ++e) {
            const TopoDS_Edge edge = TopoDS::Edge(edgeMap(e));
            if (BRep_Tool::Degenerated(edge)) continue;
            // One bad edge leaves its own NaN, not a nil for the whole body.
            try {
                BRepAdaptor_Curve curve(edge);
                const double first = curve.FirstParameter();
                const double last = curve.LastParameter();
                const double length = GCPnts_AbscissaPoint::Length(curve, first, last);
                if (!(length > 0.0) || !std::isfinite(length)) continue;
                GCPnts_AbscissaPoint half(curve, length / 2.0, first);
                if (!half.IsDone()) continue;
                const gp_Pnt p = curve.Value(half.Parameter());
                const size_t base = (size_t)(e - 1) * 3;
                out[base] = p.X();
                out[base + 1] = p.Y();
                out[base + 2] = p.Z();
            } catch (Standard_Failure &) {
                continue;
            }
        }
        return [NSData dataWithBytes:out.data() length:out.size() * sizeof(double)];
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)filletedShape:(OCCTShape *)shape
                        atWorldPoints:(NSData *)worldPoints
                               radius:(double)radius
                            tolerance:(double)tolerance
                               status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || radius <= 0.0) return nil;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) return nil;
    const double *pts = (const double *)worldPoints.bytes;

    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopTools_IndexedMapOfShape &edgeMap = M3DCachedEdgeMap(shape);
        if (edgeMap.Extent() == 0) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"the body has no edges");
            return nil;
        }

        const std::set<Standard_Integer> chosen =
            M3DNearestEdges(edgeMap, pts, count, tolerance);
        if (chosen.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"no edge within tolerance of the pick");
            return nil;
        }
        return M3DBlendEdgeSet(shape->_shape, edgeMap, chosen,
                                radius, /*isFillet*/ true, status, nil,
                                &M3DCachedEdgeFaces(shape));
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

// One fully-checked fillet attempt at `radius` on the given edges: built,
// contour-complete, per-edge generated, single-solid, analyzer-valid. The
// bisection's probe — identical checks to the committing path, so what the
// clamp says fits IS what Apply builds.
// Every chosen edge blended, one solid, valid.
static bool M3DBlendResultOK(BRepFilletAPI_LocalOperation &mk,
                              const TopTools_IndexedMapOfShape &edgeMap,
                              const std::set<Standard_Integer> &edges,
                              bool validate = true) {
    try {
        TopTools_IndexedMapOfShape resultEdges;
        TopExp::MapShapes(mk.Shape(), TopAbs_EDGE, resultEdges);
        for (Standard_Integer i : edges) {
            if (!M3DEdgeBlended(mk, edgeMap(i), resultEdges)) return false;
        }
        int solidCount = 0;
        const TopoDS_Shape single = M3DExtractSingleSolid(mk.Shape(), solidCount);
        if (solidCount != 1) return false;
        return validate ? M3DIsValid(single) : true;
    } catch (...) {
        return false;
    }
}

// Whether a blend of `size` on `edges` builds a single valid solid with
// every edge blended. A fillet (radius) or a symmetric chamfer (setback),
// built as the commit builds them, so a drag clamp and Apply agree.
static bool M3DBlendBuilds(const TopoDS_Shape &shape,
                            const TopTools_IndexedMapOfShape &edgeMap,
                            const std::set<Standard_Integer> &edges,
                            double size, bool isFillet,
                            double deadlineSeconds = kM3DKernelDeadlineSeconds,
                            bool validate = true) {
    try {
        // The SHORT deadline: a drag clamp runs ~7 of these probes, and one
        // hanging probe would wedge the drag exactly like the boolean hang.
        M3DDeadlineProgress *deadline =
            new M3DDeadlineProgress(deadlineSeconds);
        Handle(Message_ProgressIndicator) progress(deadline);
        if (isFillet) {
            BRepFilletAPI_MakeFillet mk(shape);
            for (Standard_Integer i : edges) mk.Add(size, TopoDS::Edge(edgeMap(i)));
            {
                M3DSignalScope signalScope;
                try {
                    OCC_CATCH_SIGNALS
                    mk.Build(progress->Start());
                } catch (Standard_Failure &) {
                    return false;
                }
            }
            if (deadline->Fired()) return false;
            if (!mk.IsDone() && mk.Failure() == ChFi3d_Builder::Failure_Corner) {
                M3DLegacyBlendScope legacyScope;
                BRepFilletAPI_MakeFillet legacyMk(shape);
                for (Standard_Integer i : edges) legacyMk.Add(size, TopoDS::Edge(edgeMap(i)));
                {
                    M3DSignalScope signalScope;
                    try {
                        OCC_CATCH_SIGNALS
                        legacyMk.Build(progress->Start());
                    } catch (Standard_Failure &) {
                        return false;
                    }
                }
                if (deadline->Fired()) return false;
                if (!legacyMk.IsDone() || legacyMk.NbFaultyContours() > 0) return false;
                return M3DBlendResultOK(legacyMk, edgeMap, edges, validate);
            }
            if (!mk.IsDone() || mk.NbFaultyContours() > 0) return false;
            return M3DBlendResultOK(mk, edgeMap, edges, validate);
        }
        BRepFilletAPI_MakeChamfer mk(shape);
        for (Standard_Integer i : edges) mk.Add(size, TopoDS::Edge(edgeMap(i)));
        {
            M3DSignalScope signalScope;
            try {
                OCC_CATCH_SIGNALS
                mk.Build(progress->Start());
            } catch (Standard_Failure &) {
                return false;
            }
        }
        if (deadline->Fired()) return false;
        if (!mk.IsDone()) return false;
        return M3DBlendResultOK(mk, edgeMap, edges, validate);
    } catch (...) {
        return false;
    }
}

static bool M3DFilletBuilds(const TopoDS_Shape &shape,
                             const TopTools_IndexedMapOfShape &edgeMap,
                             const std::set<Standard_Integer> &edges,
                             double radius,
                             double deadlineSeconds = kM3DKernelDeadlineSeconds) {
    return M3DBlendBuilds(shape, edgeMap, edges, radius, true, deadlineSeconds);
}

static double M3DMaxBlendSize(OCCTShape *shape, NSData *worldPoints,
                               double tolerance, bool isFillet);

+ (double)maxFilletRadiusForShape:(OCCTShape *)shape
                    atWorldPoints:(NSData *)worldPoints
                        tolerance:(double)tolerance {
    return M3DMaxBlendSize(shape, worldPoints, tolerance, true);
}

+ (double)maxChamferDistanceForShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                           tolerance:(double)tolerance {
    return M3DMaxBlendSize(shape, worldPoints, tolerance, false);
}

// The largest blend size (fillet radius or chamfer setback) the edges near
// `worldPoints` take, by bisection over real builds.
static double M3DMaxBlendSize(OCCTShape *shape, NSData *worldPoints,
                               double tolerance, bool isFillet) {
    if (shape == nil) return 0.0;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) return 0.0;
    const double *pts = (const double *)worldPoints.bytes;

    try {
        if (!M3DCachedFiniteBounds(shape)) return 0.0;
        const TopTools_IndexedMapOfShape &edgeMap = M3DCachedEdgeMap(shape);
        if (edgeMap.Extent() == 0) return 0.0;
        const std::set<Standard_Integer> chosen =
            M3DNearestEdges(edgeMap, pts, count, tolerance);
        if (chosen.empty()) return 0.0;
        const TopTools_IndexedDataMapOfShapeListOfShape &edgeFaces = M3DCachedEdgeFaces(shape);
        NSString *reason = nil;
        const std::set<Standard_Integer> qualified =
            M3DBlendableEdges(shape->_shape, edgeMap, chosen, &reason, &edgeFaces);
        if (qualified.empty()) return 0.0;

        // Upper bracket: half the body diagonal, tightened by the local
        // curvature of any cylindrical/spherical face adjacent to a chosen
        // edge — a blend can never exceed the radius of the surface it eats
        // into.
        double bmin[3], bmax[3];
        if (!M3DCachedBounds(shape, bmin, bmax)) return 0.0;
        const double dx = bmax[0] - bmin[0], dy = bmax[1] - bmin[1], dz = bmax[2] - bmin[2];
        double hi = 0.5 * sqrt(dx * dx + dy * dy + dz * dz);
        for (Standard_Integer i : qualified) {
            const TopoDS_Edge edge = TopoDS::Edge(edgeMap(i));
            if (!edgeFaces.Contains(edge)) continue;
            for (TopTools_ListOfShape::Iterator it(edgeFaces.FindFromKey(edge));
                 it.More(); it.Next()) {
                BRepAdaptor_Surface surf(TopoDS::Face(it.Value()));
                if (surf.GetType() == GeomAbs_Cylinder) {
                    hi = std::min(hi, surf.Cylinder().Radius());
                } else if (surf.GetType() == GeomAbs_Sphere) {
                    hi = std::min(hi, surf.Sphere().Radius());
                }
            }
        }
        if (!(hi > 0)) return 0.0;

        // ~7-step bisection over builds with `validate = false`, then validate
        // the winning size once (halving if it fails BRepCheck_Analyzer) so we
        // pay `BRepCheck_Analyzer` once instead of ~10 times.
        double lo = 0.0;
        if (M3DBlendBuilds(shape->_shape, edgeMap, qualified, hi, isFillet,
                           kM3DKernelDeadlineSeconds, /*validate*/ false)) {
            lo = hi;
        } else {
            const double probe = std::min(hi * 0.01, 0.05);
            if (probe > 0 && M3DBlendBuilds(shape->_shape, edgeMap, qualified, probe, isFillet,
                                            kM3DKernelDeadlineSeconds, /*validate*/ false)) {
                lo = probe;
            } else {
                // Whether a size builds is not monotonic: a tiny blend can fail
                // validity where larger ones build. 18.5A's port/body chain fails
                // at R0.05, R8 and R10 and builds from R0.1 to R5; returning 0
                // left that drag unclamped (2026-09-17). Halve down from the
                // bracket for a size that builds, all of it within one kernel
                // deadline: this runs on the main thread as the drag starts.
                const CFAbsoluteTime budgetEnd =
                    CFAbsoluteTimeGetCurrent() + kM3DKernelDeadlineSeconds;
                for (double r = 0.5 * hi; r > probe; r *= 0.5) {
                    const double left = budgetEnd - CFAbsoluteTimeGetCurrent();
                    if (left <= 0) break;
                    if (M3DBlendBuilds(shape->_shape, edgeMap, qualified, r, isFillet,
                                       left, /*validate*/ false)) {
                        lo = r;
                        hi = 2.0 * r;   // the last size tried above it failed
                        break;
                    }
                }
                if (lo == 0.0) return 0.0;
            }
            for (int step = 0; step < 7; ++step) {
                const double mid = 0.5 * (lo + hi);
                if (M3DBlendBuilds(shape->_shape, edgeMap, qualified, mid, isFillet,
                                   kM3DKernelDeadlineSeconds, /*validate*/ false)) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
        }
        const CFAbsoluteTime valEnd =
            CFAbsoluteTimeGetCurrent() + kM3DKernelDeadlineSeconds;
        if (M3DBlendBuilds(shape->_shape, edgeMap, qualified, lo, isFillet,
                           kM3DKernelDeadlineSeconds, /*validate*/ true)) {
            return lo;
        }
        double failedHi = lo;
        for (double r = 0.5 * lo; r > 1e-4; r *= 0.5) {
            double left = valEnd - CFAbsoluteTimeGetCurrent();
            if (left <= 0) break;
            if (M3DBlendBuilds(shape->_shape, edgeMap, qualified, r, isFillet,
                               left, /*validate*/ true)) {
                for (int step = 0; step < 4; ++step) {
                    left = valEnd - CFAbsoluteTimeGetCurrent();
                    if (left <= 0) break;
                    const double mid = 0.5 * (r + failedHi);
                    if (M3DBlendBuilds(shape->_shape, edgeMap, qualified, mid, isFillet,
                                       left, /*validate*/ true)) {
                        r = mid;
                    } else {
                        failedHi = mid;
                    }
                }
                return r;
            }
            failedHi = r;
        }
        return 0.0;
    } catch (...) {
        return 0.0;
    }
}

+ (nullable OCCTShape *)chamferedShape:(OCCTShape *)shape
                        atWorldPoints:(NSData *)worldPoints
                             distance:(double)distance
                            tolerance:(double)tolerance
                                status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || distance <= 0.0) return nil;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) return nil;
    const double *pts = (const double *)worldPoints.bytes;

    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopTools_IndexedMapOfShape &edgeMap = M3DCachedEdgeMap(shape);
        if (edgeMap.Extent() == 0) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"the body has no edges");
            return nil;
        }

        // Nearest-wins, same rule as the fillet path (see M3DNearestEdges).
        const std::set<Standard_Integer> chosen =
            M3DNearestEdges(edgeMap, pts, count, tolerance);
        if (chosen.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"no edge within tolerance of the pick");
            return nil;
        }
        return M3DBlendEdgeSet(shape->_shape, edgeMap, chosen,
                                distance, /*isFillet*/ false, status, nil,
                                &M3DCachedEdgeFaces(shape));
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}


/// The PLANAR face facing `dir` (outward, to tessellation noise) nearest
/// `point` within `tolerance`; 0 when none. A push/pull pick must not go to
/// whichever face is merely nearest: a point by the edge where a round meets
/// the face is as close to the round, and the round could win the tie
/// (going back to a face after editing another one, its largest render
/// triangle sat on that edge).
static Standard_Integer M3DPlanarFaceFacing(const TopTools_IndexedMapOfShape &faceMap,
                                            const double point[3], const gp_Dir &dir,
                                            double tolerance) {
    const TopoDS_Shape vertex = BRepBuilderAPI_MakeVertex(
        gp_Pnt(point[0], point[1], point[2])).Shape();
    Standard_Integer best = 0;
    double bestDistance = std::numeric_limits<double>::max();
    for (Standard_Integer i = 1; i <= faceMap.Extent(); ++i) {
        try {
            const TopoDS_Face face = TopoDS::Face(faceMap(i));
            BRepAdaptor_Surface surface(face, Standard_False);
            if (surface.GetType() != GeomAbs_Plane) continue;
            gp_Dir outward = surface.Plane().Axis().Direction();
            if (face.Orientation() == TopAbs_REVERSED) outward.Reverse();
            if (outward.Dot(dir) < 0.999) continue;
            BRepExtrema_DistShapeShape dist(vertex, face);
            if (!dist.IsDone() || dist.NbSolution() == 0) continue;
            const double d = dist.Value();
            if (d <= tolerance && d < bestDistance) { bestDistance = d; best = i; }
        } catch (...) {
            continue;
        }
    }
    return best;
}

+ (nullable OCCTShape *)pushPullToolForShape:(OCCTShape *)shape
                                      pointX:(double)px pointY:(double)py pointZ:(double)pz
                                     normalX:(double)nx normalY:(double)ny normalZ:(double)nz
                                    distance:(double)distance
                                   tolerance:(double)tolerance
                                      status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    const double normalLength = sqrt(nx * nx + ny * ny + nz * nz);
    if (shape == nil || fabs(distance) < 1e-9 || normalLength < 1e-9) return nil;

    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
        const double point[3] = {px, py, pz};
        const gp_Dir asked(nx / normalLength, ny / normalLength, nz / normalLength);
        // The pick's normal comes from the render mesh, so it agrees with the
        // kernel face to tessellation noise.
        const Standard_Integer index = M3DPlanarFaceFacing(faceMap, point, asked, tolerance);
        if (index == 0) {
            const std::set<Standard_Integer> near =
                M3DNearestFaces(faceMap, point, 1, tolerance);
            if (near.empty()) {
                M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                              @"push/pull: no face within tolerance of the pick");
            } else if (BRepAdaptor_Surface(TopoDS::Face(faceMap(*near.begin())),
                                           Standard_False).GetType() != GeomAbs_Plane) {
                M3DSetStatus(status, OCCTOpCodeKernelRefused,
                              @"push/pull: the picked face is not planar");
            } else {
                M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                              @"push/pull: the face under the pick faces another way");
            }
            return nil;
        }
        const TopoDS_Face face = TopoDS::Face(faceMap(index));
        gp_Dir outward = BRepAdaptor_Surface(face, Standard_False).Plane().Axis().Direction();
        if (face.Orientation() == TopAbs_REVERSED) outward.Reverse();

        // The face's own prism, out along the normal to add or in to remove.
        // Inward it used to be a half-space cut at the moved plane, which also
        // sliced off anything else standing above it — a boss beside the
        // face, or the rest of a face an imprint split (spec §4.17).
        BRepPrimAPI_MakePrism prism(face, gp_Vec(outward) * distance);
        M3D_GUARDED(status, "push/pull prism", prism.Build());
        if (!prism.IsDone()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"push/pull: the face could not be extruded");
            return nil;
        }
        const TopoDS_Shape tool = prism.Shape();
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        OCCTShape *out = [OCCTShape new];
        out->_shape = tool;
        return out;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTShape *)removingRoundsTangentToFaceOfShape:(OCCTShape *)shape
                                                    pointX:(double)px pointY:(double)py pointZ:(double)pz
                                                   normalX:(double)nx normalY:(double)ny normalZ:(double)nz
                                                 tolerance:(double)tolerance
                                                   corners:(NSMutableData *)corners
                                                     radii:(NSMutableData *)radii
                                                    status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    const double normalLength = sqrt(nx * nx + ny * ny + nz * nz);
    if (shape == nil || normalLength < 1e-9) return nil;
    try {
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
        const double point[3] = {px, py, pz};
        const gp_Dir asked(nx / normalLength, ny / normalLength, nz / normalLength);
        const Standard_Integer index = M3DPlanarFaceFacing(faceMap, point, asked, tolerance);
        if (index == 0) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"no planar face under the pick");
            return nil;
        }
        const TopoDS_Face face = TopoDS::Face(faceMap(index));
        BRepAdaptor_Surface surface(face, Standard_False);

        TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;
        TopExp::MapShapesAndAncestors(shape->_shape, TopAbs_EDGE, TopAbs_FACE, edgeFaces);

        TopTools_ListOfShape rounds;
        TopTools_MapOfShape seen;
        std::vector<double> cornerValues, radiusValues;
        for (TopExp_Explorer ex(face, TopAbs_EDGE); ex.More(); ex.Next()) {
            const TopoDS_Edge edge = TopoDS::Edge(ex.Current());
            BRepAdaptor_Curve curve(edge);
            if (curve.GetType() != GeomAbs_Line || !edgeFaces.Contains(edge)) continue;
            for (TopTools_ListIteratorOfListOfShape it(edgeFaces.FindFromKey(edge));
                 it.More(); it.Next()) {
                const TopoDS_Face neighbour = TopoDS::Face(it.Value());
                if (neighbour.IsSame(face) || seen.Contains(neighbour)) continue;
                BRepAdaptor_Surface round(neighbour, Standard_False);
                if (round.GetType() != GeomAbs_Cylinder) continue;
                const gp_Cylinder cylinder = round.Cylinder();
                const gp_Ax1 axis = cylinder.Axis();
                const double r = cylinder.Radius();
                // Tangent to the face: the radius at the shared edge points
                // along the face normal (the round meets it with no kink).
                const gp_Pnt p = curve.Value(0.5 * (curve.FirstParameter() + curve.LastParameter()));
                const gp_Vec along(axis.Direction());
                gp_Vec fromAxis(axis.Location(), p);
                const gp_Pnt centre = axis.Location().Translated(
                    along * fromAxis.Dot(along));
                gp_Vec toFace(centre, p);
                if (toFace.Magnitude() < 1e-9) continue;
                toFace.Normalize();
                const gp_Dir faceNormal = surface.Plane().Axis().Direction();
                if (fabs(toFace.Dot(gp_Vec(faceNormal))) < 0.999) continue;
                if (fabs(gp_Vec(axis.Direction()).Dot(gp_Vec(curve.Line().Direction()))) < 0.999)
                    continue;
                // The round's other straight edge: where it meets the far face.
                bool found = false;
                gp_Vec toOther;
                for (TopExp_Explorer ee(neighbour, TopAbs_EDGE); ee.More(); ee.Next()) {
                    const TopoDS_Edge other = TopoDS::Edge(ee.Current());
                    if (other.IsSame(edge)) continue;
                    BRepAdaptor_Curve oc(other);
                    if (oc.GetType() != GeomAbs_Line) continue;
                    const gp_Lin line = oc.Line();
                    const gp_Pnt q = line.Location().Translated(
                        gp_Vec(line.Direction()) * gp_Vec(line.Location(), centre)
                            .Dot(gp_Vec(line.Direction())));
                    gp_Vec v(centre, q);
                    if (fabs(v.Magnitude() - r) > 1e-4 * std::max(1.0, r)) continue;
                    v.Normalize();
                    if (fabs(v.Dot(toFace)) > 0.999) continue;   // the same side
                    toOther = v;
                    found = true;
                    break;
                }
                if (!found) continue;
                // Where the two tangent planes meet: the sharp edge the round
                // replaced, at the middle of the shared edge.
                const double c = toFace.Dot(toOther);
                const gp_Vec offset = (toFace + toOther) * (r / (1.0 + c));
                const gp_Pnt corner = centre.Translated(offset);
                // Only a far face square to this one: the push/pull moves the
                // face along its normal and extrudes its own prism, so that
                // is when the sharp edge simply moves with it (n · d). A
                // leaning far face would leave part of itself past the moved
                // face — there is no one edge to round again — so its round
                // is left to the plain push/pull.
                if (fabs(toOther.Dot(gp_Vec(faceNormal))) > 1e-3) continue;
                seen.Add(neighbour);
                rounds.Append(neighbour);
                cornerValues.insert(cornerValues.end(), {corner.X(), corner.Y(), corner.Z()});
                radiusValues.push_back(r);
            }
        }
        if (rounds.IsEmpty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"no round is tangent to the face");
            return nil;
        }

        BRepAlgoAPI_Defeaturing defeature;
        defeature.SetShape(shape->_shape);
        defeature.AddFacesToRemove(rounds);
        defeature.SetRunParallel(Standard_False);
        defeature.SetToFillHistory(Standard_False);
        M3D_GUARDED(status, "remove rounds", defeature.Build());
        if (!defeature.IsDone() || defeature.HasErrors()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the rounds beside the face could not be removed");
            return nil;
        }
        [corners appendBytes:cornerValues.data() length:cornerValues.size() * sizeof(double)];
        [radii appendBytes:radiusValues.data() length:radiusValues.size() * sizeof(double)];
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        OCCTShape *out = [OCCTShape new];
        out->_shape = defeature.Shape();
        return out;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTShape *)draftedShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                        angleRadians:(double)angleRadians
                          directionX:(double)dx directionY:(double)dy directionZ:(double)dz
                      neutralOriginX:(double)ox neutralOriginY:(double)oy neutralOriginZ:(double)oz
                      neutralNormalX:(double)nx neutralNormalY:(double)ny neutralNormalZ:(double)nz
                           tolerance:(double)tolerance
                              status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || fabs(angleRadians) < 1e-9) return nil;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) return nil;
    const double *pts = (const double *)worldPoints.bytes;

    try {
        if (!M3DFiniteBounds(shape->_shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        int inputSolids = 0;
        TopoDS_Shape input = M3DExtractSingleSolid(shape->_shape, inputSolids);
        if (input.IsNull()) input = shape->_shape;

        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(input, TopAbs_FACE, faceMap);
        const std::set<Standard_Integer> chosen =
            M3DNearestFaces(faceMap, pts, count, tolerance);
        if (chosen.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"no face within tolerance of the pick");
            return nil;
        }

        const gp_Dir pull(dx, dy, dz);
        const gp_Pln neutral(gp_Pnt(ox, oy, oz), gp_Dir(nx, ny, nz));
        BRepOffsetAPI_DraftAngle mk(input);
        for (Standard_Integer i : chosen) {
            const TopoDS_Face face = TopoDS::Face(faceMap(i));
            // Sign checked against the mesh path (DraftFaceBRepTests): OCCT's
            // positive angle already NARROWS the section along the pull
            // direction, matching the app's convention.
            mk.Add(face, pull, angleRadians, neutral, Standard_True);
            if (!mk.AddDone()) {
                M3DSetStatus(status, OCCTOpCodeKernelRefused,
                              [NSString stringWithFormat:
                               @"draft: face %d cannot take this draft (it may be "
                               @"parallel to the neutral plane, or the angle too large)",
                               (int)i]);
                return nil;
            }
        }
        M3D_GUARDED(status, "draft", mk.Build());
        if (!mk.IsDone() || mk.Shape().IsNull()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"draft: the kernel could not rebuild the drafted faces");
            return nil;
        }
        const TopoDS_Shape valid = M3DHealAndValidate(mk.Shape());
        if (valid.IsNull()) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult,
                          @"draft: the drafted solid failed validity checking");
            return nil;
        }
        int outSolids = 0;
        const TopoDS_Shape single = M3DExtractSingleSolid(valid, outSolids);
        if (single.IsNull()) {
            M3DSetStatus(status, OCCTOpCodeMultiSolid,
                          @"draft: the result is not a single solid");
            return nil;
        }
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        OCCTShape *out = [OCCTShape new];
        out->_shape = single;
        return out;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (NSData *)vertexPositionsOfShape:(OCCTShape *)shape {
    NSMutableData *out = [NSMutableData data];
    if (shape == nil || shape->_shape.IsNull()) return out;
    try {
        int solids = 0;
        TopoDS_Shape input = M3DExtractSingleSolid(shape->_shape, solids);
        if (input.IsNull()) input = shape->_shape;
        TopTools_IndexedMapOfShape vertices;
        TopExp::MapShapes(input, TopAbs_VERTEX, vertices);
        for (Standard_Integer i = 1; i <= vertices.Extent(); i++) {
            const gp_Pnt p = BRep_Tool::Pnt(TopoDS::Vertex(vertices(i)));
            const double xyz[3] = {p.X(), p.Y(), p.Z()};
            [out appendBytes:xyz length:sizeof xyz];
        }
    } catch (...) {
        return [NSData data];
    }
    return out;
}

// Newell's polygon normal: robust for any simple loop, and its sign follows
// the loop's winding — which is the whole point here.
static gp_XYZ M3DNewell(const std::vector<gp_Pnt> &loop) {
    gp_XYZ n(0, 0, 0);
    const size_t count = loop.size();
    for (size_t i = 0; i < count; i++) {
        const gp_Pnt &a = loop[i];
        const gp_Pnt &b = loop[(i + 1) % count];
        n.SetX(n.X() + (a.Y() - b.Y()) * (a.Z() + b.Z()));
        n.SetY(n.Y() + (a.Z() - b.Z()) * (a.X() + b.X()));
        n.SetZ(n.Z() + (a.X() - b.X()) * (a.Y() + b.Y()));
    }
    return n;
}

+ (nullable OCCTShape *)shapeByTransformingVertices:(OCCTShape *)shape
                                      vertexIndices:(NSData *)vertexIndices
                                             matrix:(NSData *)matrix
                                          tolerance:(double)tolerance
                                             status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    const NSUInteger count = vertexIndices.length / sizeof(int32_t);
    if (shape == nil || count == 0 || matrix.length != 12 * sizeof(double)) return nil;
    const int32_t *indices = (const int32_t *)vertexIndices.bytes;
    const double *m = (const double *)matrix.bytes;
    // How far a rebuilt face may stray from its new plane. Exact moves land
    // at rounding noise; a twisted wall misses by millimetres.
    const double planeTolerance = std::max(1e-6, std::min(tolerance, 1e-4));

    try {
        if (!M3DFiniteBounds(shape->_shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        int inputSolids = 0;
        const TopoDS_Shape input = M3DExtractSingleSolid(shape->_shape, inputSolids);
        if (input.IsNull()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"face deform: the body is not a single solid");
            return nil;
        }
        gp_Trsf trsf;
        trsf.SetValues(m[0], m[1], m[2], m[3],
                       m[4], m[5], m[6], m[7],
                       m[8], m[9], m[10], m[11]);

        TopTools_IndexedMapOfShape vertexMap;
        TopExp::MapShapes(input, TopAbs_VERTEX, vertexMap);
        std::vector<bool> moved(vertexMap.Extent() + 1, false);
        for (NSUInteger k = 0; k < count; k++) {
            const Standard_Integer i = indices[k] + 1;
            if (i < 1 || i > vertexMap.Extent()) {
                M3DSetStatus(status, OCCTOpCodeKernelRefused,
                              @"face deform: vertex index out of range");
                return nil;
            }
            moved[i] = true;
        }
        auto isMoved = [&](const TopoDS_Shape &v) {
            const Standard_Integer i = vertexMap.FindIndex(v);
            return i > 0 && moved[i];
        };

        // Each face is kept (no corner moves), carried whole by the
        // transform (every corner moves), or rebuilt on a new plane.
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(input, TopAbs_FACE, faceMap);
        enum { kKept = 0, kCarried = 1, kRebuilt = 2 };
        std::vector<int> kind(faceMap.Extent() + 1, kKept);
        int carriedCount = 0, rebuiltCount = 0;
        for (Standard_Integer f = 1; f <= faceMap.Extent(); f++) {
            TopTools_IndexedMapOfShape corners;
            TopExp::MapShapes(faceMap(f), TopAbs_VERTEX, corners);
            int movedCorners = 0;
            for (Standard_Integer c = 1; c <= corners.Extent(); c++) {
                if (isMoved(corners(c))) movedCorners++;
            }
            if (movedCorners == 0) continue;
            if (movedCorners == corners.Extent()) {
                kind[f] = kCarried;
                carriedCount++;
            } else {
                kind[f] = kRebuilt;
                rebuiltCount++;
            }
        }
        if (carriedCount + rebuiltCount == 0) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"face deform: no face has a moving corner");
            return nil;
        }

        BRep_Builder builder;
        // Images, keyed by the old sub-shape (IsSame), stored in the old
        // shape's FORWARD sense.
        TopTools_DataMapOfShapeShape newVertex, newEdge, newFace;

        // Carried faces go through the transform TOGETHER, so an edge two of
        // them share stays one edge.
        std::unique_ptr<BRepBuilderAPI_Transform> carrier;
        if (carriedCount > 0) {
            TopoDS_Compound carried;
            builder.MakeCompound(carried);
            for (Standard_Integer f = 1; f <= faceMap.Extent(); f++) {
                if (kind[f] == kCarried) builder.Add(carried, faceMap(f));
            }
            carrier.reset(new BRepBuilderAPI_Transform(trsf));
            M3D_GUARDED(status, "face deform", carrier->Perform(carried, Standard_True));
            if (!carrier->IsDone()) {
                M3DSetStatus(status, OCCTOpCodeKernelRefused,
                              @"face deform: the face could not be transformed");
                return nil;
            }
            TopTools_IndexedMapOfShape carriedEdges, carriedVertices;
            TopExp::MapShapes(carried, TopAbs_EDGE, carriedEdges);
            TopExp::MapShapes(carried, TopAbs_VERTEX, carriedVertices);
            for (Standard_Integer i = 1; i <= carriedEdges.Extent(); i++) {
                const TopoDS_Shape e = carriedEdges(i).Oriented(TopAbs_FORWARD);
                newEdge.Bind(e, carrier->ModifiedShape(e));
            }
            for (Standard_Integer i = 1; i <= carriedVertices.Extent(); i++) {
                const TopoDS_Shape v = carriedVertices(i).Oriented(TopAbs_FORWARD);
                newVertex.Bind(v, carrier->ModifiedShape(v));
            }
            for (Standard_Integer f = 1; f <= faceMap.Extent(); f++) {
                if (kind[f] != kCarried) continue;
                const TopoDS_Shape face = faceMap(f).Oriented(TopAbs_FORWARD);
                newFace.Bind(face, carrier->ModifiedShape(face));
            }
        }

        NSString *why = nil;
        auto imageVertex = [&](const TopoDS_Vertex &v) -> TopoDS_Vertex {
            if (!isMoved(v)) return v;
            if (newVertex.IsBound(v)) return TopoDS::Vertex(newVertex.Find(v));
            TopoDS_Vertex nv;
            builder.MakeVertex(nv, BRep_Tool::Pnt(v).Transformed(trsf), BRep_Tool::Tolerance(v));
            newVertex.Bind(v, nv);
            return nv;
        };
        auto imageEdge = [&](const TopoDS_Edge &e) -> TopoDS_Edge {
            if (newEdge.IsBound(e)) return TopoDS::Edge(newEdge.Find(e));
            TopoDS_Vertex v1, v2;
            TopExp::Vertices(TopoDS::Edge(e.Oriented(TopAbs_FORWARD)), v1, v2);
            const bool m1 = !v1.IsNull() && isMoved(v1);
            const bool m2 = !v2.IsNull() && isMoved(v2);
            if (!m1 && !m2) {
                const TopoDS_Edge same = TopoDS::Edge(e.Oriented(TopAbs_FORWARD));
                newEdge.Bind(e, same);
                return same;
            }
            BRepAdaptor_Curve curve(e);
            if (curve.GetType() != GeomAbs_Line) {
                why = @"face deform: a curved edge running off the face would have to bend";
                return TopoDS_Edge();
            }
            const TopoDS_Vertex n1 = imageVertex(v1), n2 = imageVertex(v2);
            if (BRep_Tool::Pnt(n1).Distance(BRep_Tool::Pnt(n2)) < 1e-7) {
                why = @"face deform: an edge would shrink to nothing";
                return TopoDS_Edge();
            }
            BRepBuilderAPI_MakeEdge mk(n1, n2);
            if (!mk.IsDone()) {
                why = @"face deform: an edge could not be rebuilt";
                return TopoDS_Edge();
            }
            const TopoDS_Edge out = mk.Edge();
            newEdge.Bind(e, out);
            return out;
        };
        auto imageEdgeForRuled = [&](const TopoDS_Edge &e) -> TopoDS_Edge {
            const TopoDS_Edge fwd = TopoDS::Edge(e.Oriented(TopAbs_FORWARD));
            if (newEdge.IsBound(fwd)) return TopoDS::Edge(newEdge.Find(fwd));
            TopoDS_Vertex v1, v2;
            TopExp::Vertices(fwd, v1, v2);
            const bool m1 = !v1.IsNull() && isMoved(v1);
            const bool m2 = !v2.IsNull() && isMoved(v2);
            if (!m1 && !m2) {
                newEdge.Bind(fwd, fwd);
                return fwd;
            }
            if (BRep_Tool::Degenerated(fwd)) {
                return TopoDS_Edge();
            }
            BRepAdaptor_Curve curve(fwd);
            if (m1 && m2 && curve.GetType() != GeomAbs_Line) {
                BRepBuilderAPI_Transform tr(fwd, trsf, Standard_True);
                if (!tr.IsDone() || tr.Shape().IsNull()) {
                    why = @"face deform: a curved edge could not be transformed";
                    return TopoDS_Edge();
                }
                const TopoDS_Edge out = TopoDS::Edge(tr.Shape().Oriented(TopAbs_FORWARD));
                newEdge.Bind(fwd, out);
                return out;
            }
            if (curve.GetType() != GeomAbs_Line) {
                why = @"face deform: a curved edge running off the face would have to bend";
                return TopoDS_Edge();
            }
            const TopoDS_Vertex n1 = imageVertex(v1), n2 = imageVertex(v2);
            if (BRep_Tool::Pnt(n1).Distance(BRep_Tool::Pnt(n2)) < 1e-7) {
                why = @"face deform: an edge would shrink to nothing";
                return TopoDS_Edge();
            }
            BRepBuilderAPI_MakeEdge mk(n1, n2);
            if (!mk.IsDone()) {
                why = @"face deform: an edge could not be rebuilt";
                return TopoDS_Edge();
            }
            const TopoDS_Edge out = TopoDS::Edge(mk.Edge().Oriented(TopAbs_FORWARD));
            newEdge.Bind(fwd, out);
            return out;
        };
        auto midNormal = [](const TopoDS_Face &face) -> gp_Vec {
            Standard_Real u1, u2, v1, v2;
            BRepTools::UVBounds(face, u1, u2, v1, v2);
            if (!std::isfinite(u1) || !std::isfinite(u2) || !std::isfinite(v1) || !std::isfinite(v2)) {
                return gp_Vec(0, 0, 0);
            }
            BRepGProp_Face gf(face);
            gp_Pnt p;
            gp_Vec n;
            gf.Normal(0.5 * (u1 + u2), 0.5 * (v1 + v2), p, n);
            return n;
        };
        auto rebuildRuledFace = [&](const TopoDS_Face &oldF) -> TopoDS_Face {
            int wireCount = 0;
            TopoDS_Wire outer;
            for (TopoDS_Iterator wi(oldF, Standard_False); wi.More(); wi.Next()) {
                if (wi.Value().ShapeType() != TopAbs_WIRE) continue;
                wireCount++;
                if (wireCount == 1) outer = TopoDS::Wire(wi.Value());
            }
            if (wireCount != 1 || outer.IsNull()) {
                why = @"face deform: a wall with holes cannot be bent exactly";
                return TopoDS_Face();
            }
            // Collect non-degenerated edges in wire order.
            std::vector<TopoDS_Edge> wireEdges;
            for (BRepTools_WireExplorer wx(outer, oldF); wx.More(); wx.Next()) {
                const TopoDS_Edge e = wx.Current();
                if (BRep_Tool::Degenerated(e)) continue;
                wireEdges.push_back(e);
            }
            if (wireEdges.size() < 2) {
                why = @"face deform: a face beside the moved one could not be rebuilt";
                return TopoDS_Face();
            }
            TopoDS_Face rf;
            const gp_Vec oldN = midNormal(oldF);

            // Rule 2: 4 straight edges (non-planar quad) -> ruled surface between opposite edges.
            // Pair them using their original loop traversal order (e0: v0->v1, e2: v2->v3, so
            // e0 and e2.Reversed() both run v0->v1 and v3->v2). Never compare world dot products,
            // because twists past 90° reverse the dot product and would create a bow-tie surface.
            if (wireEdges.size() == 4) {
                bool allLines = true;
                for (const TopoDS_Edge &e : wireEdges) {
                    BRepAdaptor_Curve c(e);
                    if (c.GetType() != GeomAbs_Line) { allLines = false; break; }
                }
                if (allLines) {
                    auto orientedImage = [&](const TopoDS_Edge &orig) -> TopoDS_Edge {
                        const TopoDS_Edge img = imageEdgeForRuled(orig);
                        if (img.IsNull()) return img;
                        return TopoDS::Edge(img.Oriented(orig.Orientation()));
                    };
                    const TopoDS_Edge ne0 = orientedImage(wireEdges[0]);
                    const TopoDS_Edge ne2 = orientedImage(wireEdges[2]);
                    if (!ne0.IsNull() && !ne2.IsNull()) {
                        rf = BRepFill::Face(ne0, TopoDS::Edge(ne2.Reversed()));
                    }
                }
            }

            // Rule 3: A moved edge or closed rim opposite a kept one, joined by straight sides
            // (e.g. cylinder wall or arc wall).
            if (rf.IsNull()) {
                std::vector<TopoDS_Edge> movedEdges, keptEdges, sideEdges;
                bool sideValid = true;
                for (const TopoDS_Edge &e : wireEdges) {
                    TopoDS_Vertex v1, v2;
                    TopExp::Vertices(TopoDS::Edge(e.Oriented(TopAbs_FORWARD)), v1, v2);
                    const bool m1 = !v1.IsNull() && isMoved(v1);
                    const bool m2 = !v2.IsNull() && isMoved(v2);
                    if (m1 && m2) movedEdges.push_back(e);
                    else if (!m1 && !m2) keptEdges.push_back(e);
                    else {
                        BRepAdaptor_Curve c(e);
                        if (c.GetType() != GeomAbs_Line) sideValid = false;
                        sideEdges.push_back(e);
                    }
                }
                if (sideValid && movedEdges.size() == 1 && keptEdges.size() == 1 &&
                    (sideEdges.size() == 1 || sideEdges.size() == 2)) {
                    const TopoDS_Edge mE = imageEdgeForRuled(movedEdges[0]);
                    const TopoDS_Edge kE = imageEdgeForRuled(keptEdges[0]);
                    if (!mE.IsNull() && !kE.IsNull()) {
                        BRepAdaptor_Curve ck(kE), cm(mE);
                        if (ck.IsClosed() && cm.IsClosed()) {
                            // Closed curves (e.g. full cylinder rims) keep their rigid-transform
                            // winding; reversing them at angles > 90° would create a pinched hourglass.
                            rf = BRepFill::Face(kE, mE);
                        } else {
                            // Open edges/arcs use their original loop-traversal order (with the
                            // opposite edge reversed), avoiding world dot-product flips past 90°.
                            const TopoDS_Edge kOriented = TopoDS::Edge(kE.Oriented(keptEdges[0].Orientation()));
                            const TopoDS_Edge mOriented = TopoDS::Edge(mE.Oriented(movedEdges[0].Orientation()).Reversed());
                            rf = BRepFill::Face(kOriented, mOriented);
                        }
                    }
                }
            }

            // Rule 4: Anything else (more sides, curved sides, no holes) via BRepFill_Filling.
            if (rf.IsNull()) {
                std::vector<TopoDS_Edge> imgEdges;
                imgEdges.reserve(wireEdges.size());
                bool ok = true;
                for (const TopoDS_Edge &e : wireEdges) {
                    const TopoDS_Edge ne = imageEdgeForRuled(e);
                    if (ne.IsNull()) { ok = false; break; }
                    imgEdges.push_back(ne);
                }
                if (ok && imgEdges.size() >= 2) {
                    BRepFill_Filling fill(3, 15, 2, Standard_False, 0.0001, 0.001, 0.01, 0.1, 8, 9);
                    for (const TopoDS_Edge &ne : imgEdges) {
                        fill.Add(ne, GeomAbs_C0);
                    }
                    fill.Build();
                    const double maxErr = std::max(tolerance, 1e-3);
                    if (fill.IsDone() && fill.G0Error() <= maxErr) {
                        rf = fill.Face();
                    }
                }
            }

            if (rf.IsNull()) {
                why = why ?: @"face deform: a bent wall could not be built exactly";
                return TopoDS_Face();
            }
            const gp_Vec newN = midNormal(rf);
            if (oldN.Magnitude() > 1e-9 && newN.Magnitude() > 1e-9 && oldN.Dot(newN) < 0.0) {
                rf.Reverse();
            }
            return rf;
        };

        bool usedRuled = false;
        auto rebuildFace = [&](const TopoDS_Face &old) -> TopoDS_Face {
            const TopoDS_Face oldF = TopoDS::Face(old.Oriented(TopAbs_FORWARD));
            BRepAdaptor_Surface surface(oldF, Standard_False);
            if (surface.GetType() == GeomAbs_Plane) {
                const gp_Dir oldAxis = surface.Plane().Axis().Direction();
                std::vector<gp_Pnt> oldLoop, newLoop;
                const TopoDS_Wire outer = BRepTools::OuterWire(oldF);
                for (BRepTools_WireExplorer wx(outer, oldF); wx.More(); wx.Next()) {
                    const TopoDS_Vertex v = wx.CurrentVertex();
                    oldLoop.push_back(BRep_Tool::Pnt(v));
                    newLoop.push_back(BRep_Tool::Pnt(imageVertex(v)));
                }
                const gp_XYZ before = M3DNewell(oldLoop), after = M3DNewell(newLoop);
                if (oldLoop.size() >= 3 && before.Modulus() >= 1e-12 && after.Modulus() >= 1e-12) {
                    const double sense = before.Dot(oldAxis.XYZ()) >= 0 ? 1.0 : -1.0;
                    const gp_Dir axis(after * sense);
                    Handle(Geom_Plane) plane = new Geom_Plane(newLoop[0], axis);

                    TopoDS_Face nf;
                    builder.MakeFace(nf, plane, BRep_Tool::Tolerance(oldF));
                    bool edgesOk = true;
                    for (TopoDS_Iterator wi(oldF, Standard_False); wi.More(); wi.Next()) {
                        if (wi.Value().ShapeType() != TopAbs_WIRE) continue;
                        const TopoDS_Wire w = TopoDS::Wire(wi.Value());
                        TopoDS_Wire nw;
                        builder.MakeWire(nw);
                        for (TopoDS_Iterator ei(w, Standard_False); ei.More(); ei.Next()) {
                            const TopoDS_Edge e = TopoDS::Edge(ei.Value());
                            const TopoDS_Edge ne = imageEdge(e);
                            if (ne.IsNull()) { edgesOk = false; break; }
                            builder.Add(nw, ne.Oriented(e.Orientation()));
                        }
                        if (!edgesOk) break;
                        nw.Closed(w.Closed());
                        builder.Add(nf, nw.Oriented(w.Orientation()));
                    }
                    if (edgesOk) {
                        // Still flat? Every edge, curved ones included, must lie on the
                        // new plane — otherwise fall through to the exact ruled wall builder.
                        const gp_Pln pln = plane->Pln();
                        bool flat = true;
                        for (TopExp_Explorer ex(nf, TopAbs_EDGE); ex.More(); ex.Next()) {
                            const TopoDS_Edge e = TopoDS::Edge(ex.Current());
                            BRepAdaptor_Curve c(e);
                            for (int s = 0; s <= 4; s++) {
                                const double t = c.FirstParameter()
                                    + (c.LastParameter() - c.FirstParameter()) * s / 4.0;
                                if (pln.Distance(c.Value(t)) > planeTolerance) {
                                    flat = false;
                                    break;
                                }
                            }
                            if (!flat) break;
                        }
                        if (flat) {
                            const gp_XYZ beforeDir = before.Normalized();
                            const gp_XYZ afterDir = after.Normalized();
                            // Reject planar faces that inverted or self-intersected in their plane
                            // (e.g. an edge rotated past the opposite side of a box). Only run
                            // after `flat` is confirmed so twisted non-planar walls still fall
                            // through to `rebuildRuledFace`.
                            if (beforeDir.Dot(afterDir) < -0.95) {
                                why = @"The shape would pass through itself at this angle.";
                                return TopoDS_Face();
                            }
                            if (newLoop.size() >= 4) {
                                const gp_XYZ nrm = afterDir;
                                const gp_XYZ ref = std::abs(nrm.X()) < 0.9 ? gp_XYZ(1, 0, 0) : gp_XYZ(0, 1, 0);
                                const gp_XYZ u = nrm.Crossed(ref).Normalized();
                                const gp_XYZ v = nrm.Crossed(u).Normalized();
                                std::vector<std::pair<double, double>> pts2d;
                                pts2d.reserve(newLoop.size());
                                const gp_XYZ origin = newLoop[0].XYZ();
                                for (const gp_Pnt &p : newLoop) {
                                    const gp_XYZ d = p.XYZ() - origin;
                                    pts2d.push_back({d.Dot(u), d.Dot(v)});
                                }
                                auto orient2d = [](std::pair<double, double> a,
                                                   std::pair<double, double> b,
                                                   std::pair<double, double> c) -> double {
                                    return (b.first - a.first) * (c.second - a.second)
                                         - (b.second - a.second) * (c.first - a.first);
                                };
                                const size_t nPts = pts2d.size();
                                for (size_t i = 0; i < nPts; ++i) {
                                    const auto a1 = pts2d[i];
                                    const auto a2 = pts2d[(i + 1) % nPts];
                                    for (size_t j = i + 2; j < nPts; ++j) {
                                        if (i == 0 && j == nPts - 1) continue;
                                        const auto b1 = pts2d[j];
                                        const auto b2 = pts2d[(j + 1) % nPts];
                                        const double o1 = orient2d(a1, a2, b1);
                                        const double o2 = orient2d(a1, a2, b2);
                                        const double o3 = orient2d(b1, b2, a1);
                                        const double o4 = orient2d(b1, b2, a2);
                                        if (o1 * o2 < -1e-12 && o3 * o4 < -1e-12) {
                                            why = @"The shape would pass through itself at this angle.";
                                            return TopoDS_Face();
                                        }
                                    }
                                }
                            }
                            for (TopExp_Explorer ex(nf, TopAbs_EDGE); ex.More(); ex.Next()) {
                                BRepLib::BuildPCurveForEdgeOnPlane(TopoDS::Edge(ex.Current()), nf);
                            }
                            return nf;
                        }
                    }
                }
            }
            // Curved face or non-planar quad/wall: try exact ruled / filling surface.
            why = nil;
            const TopoDS_Face ruled = rebuildRuledFace(oldF);
            if (!ruled.IsNull()) {
                usedRuled = true;
            }
            return ruled;
        };

        for (Standard_Integer f = 1; f <= faceMap.Extent(); f++) {
            if (kind[f] != kRebuilt) continue;
            TopoDS_Face nf;
            M3D_GUARDED(status, "face deform", nf = rebuildFace(TopoDS::Face(faceMap(f))));
            if (nf.IsNull()) {
                const BOOL isSelfInter = [why containsString:@"pass through itself"];
                M3DSetStatus(status,
                              isSelfInter ? OCCTOpCodeInvalidResult : OCCTOpCodeKernelRefused,
                              why ?: @"face deform: a face could not be rebuilt");
                return nil;
            }
            newFace.Bind(faceMap(f).Oriented(TopAbs_FORWARD), nf);
        }

        // Same shells, same face order, images swapped in.
        TopoDS_Solid solid;
        TopoDS_Shape sewnForFallback;
        if (usedRuled) {
            const double sewTol = std::max(1e-5, tolerance);
            BRepBuilderAPI_Sewing sewing(sewTol);
            std::vector<std::pair<TopoDS_Shape, TopAbs_Orientation>> orderedFaces;
            for (TopoDS_Iterator si(input, Standard_False); si.More(); si.Next()) {
                if (si.Value().ShapeType() != TopAbs_SHELL) continue;
                for (TopoDS_Iterator fi(si.Value(), Standard_False); fi.More(); fi.Next()) {
                    const TopoDS_Shape f = fi.Value();
                    // Copy kept faces before sewing so `input`'s sub-shapes are never mutated.
                    TopoDS_Shape img;
                    TopAbs_Orientation composed = f.Orientation();
                    if (newFace.IsBound(f)) {
                        const TopoDS_Shape found = newFace.Find(f);
                        composed = TopAbs::Compose(found.Orientation(), f.Orientation());
                        img = found.Oriented(composed);
                    } else {
                        img = BRepBuilderAPI_Copy(f).Shape().Oriented(composed);
                    }
                    orderedFaces.push_back({img, composed});
                    sewing.Add(img);
                }
            }
            M3D_GUARDED(status, "face deform", sewing.Perform());
            const TopoDS_Shape sewn = sewing.SewedShape();
            sewnForFallback = sewn;
            // Rebuild shell in the exact original face order using sewing images
            // and the orientations sewing computed for the closed shell.
            TopoDS_Shell orderedShell;
            builder.MakeShell(orderedShell);
            int addedFaces = 0;
            for (const auto &entry : orderedFaces) {
                TopoDS_Shape mapped = entry.first;
                if (sewing.IsModifiedSubShape(entry.first)) {
                    mapped = sewing.ModifiedSubShape(entry.first);
                } else if (sewing.IsModified(entry.first)) {
                    mapped = sewing.Modified(entry.first);
                }
                if (mapped.IsNull() || mapped.ShapeType() != TopAbs_FACE) {
                    mapped = entry.first;
                }
                builder.Add(orderedShell, mapped.Oriented(entry.second));
                addedFaces++;
            }
            orderedShell.Closed(Standard_True);
            BRepBuilderAPI_MakeSolid mkSolid;
            if (addedFaces > 0) {
                mkSolid.Add(orderedShell);
            } else {
                for (TopExp_Explorer ex(sewn, TopAbs_SHELL); ex.More(); ex.Next()) {
                    mkSolid.Add(TopoDS::Shell(ex.Current()));
                }
            }
            if (!mkSolid.IsDone()) {
                M3DSetStatus(status, OCCTOpCodeInvalidResult,
                              @"face deform: could not sew the bent walls into a closed solid");
                return nil;
            }
            solid = mkSolid.Solid();
            if (M3DVolume(solid) < -1e-9) {
                solid.Reverse();
            }
        } else {
            builder.MakeSolid(solid);
            for (TopoDS_Iterator si(input, Standard_False); si.More(); si.Next()) {
                if (si.Value().ShapeType() != TopAbs_SHELL) continue;
                const TopoDS_Shape shell = si.Value();
                TopoDS_Shell ns;
                builder.MakeShell(ns);
                for (TopoDS_Iterator fi(shell, Standard_False); fi.More(); fi.Next()) {
                    const TopoDS_Shape f = fi.Value();
                    if (newFace.IsBound(f)) {
                        const TopoDS_Shape found = newFace.Find(f);
                        const TopAbs_Orientation composed = TopAbs::Compose(found.Orientation(), f.Orientation());
                        builder.Add(ns, found.Oriented(composed));
                    } else {
                        builder.Add(ns, f);
                    }
                }
                ns.Closed(shell.Closed());
                builder.Add(solid, ns.Oriented(shell.Orientation()));
            }
        }

        TopoDS_Shape valid = M3DHealAndValidate(solid);
        int outSolids = 0;
        TopoDS_Shape single = valid.IsNull() ? TopoDS_Shape() : M3DExtractSingleSolid(valid, outSolids);
        if (usedRuled && single.IsNull() && !sewnForFallback.IsNull()) {
            // Fall back to the shell directly produced by BRepBuilderAPI_Sewing.
            BRepBuilderAPI_MakeSolid mkSewn;
            for (TopExp_Explorer ex(sewnForFallback, TopAbs_SHELL); ex.More(); ex.Next()) {
                mkSewn.Add(TopoDS::Shell(ex.Current()));
            }
            if (mkSewn.IsDone()) {
                TopoDS_Solid sewnSolid = mkSewn.Solid();
                if (M3DVolume(sewnSolid) < -1e-9) sewnSolid.Reverse();
                valid = M3DHealAndValidate(sewnSolid);
                outSolids = 0;
                single = valid.IsNull() ? TopoDS_Shape() : M3DExtractSingleSolid(valid, outSolids);
            }
        }
        if (valid.IsNull()) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult,
                          @"face deform: the deformed solid failed validity checking");
            return nil;
        }
        if (single.IsNull()) {
            M3DSetStatus(status, OCCTOpCodeMultiSolid,
                          @"face deform: the result is not a single solid");
            return nil;
        }
        if (M3DVolume(single) <= 1e-9) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult,
                          @"The shape would pass through itself at this angle.");
            return nil;
        }
        // Check for self-intersection (both ruled and planar crossings).
        // Fails closed on timeout or exception so unverified solids are never committed.
        // When self-intersection is detected, attempt strict orientation-based
        // trimming via BOPAlgo_MakerVolume (never picking regions by size).
        enum class SelfCheck { kClean, kIntersects, kCheckFailed };
        auto checkSelfIntersection = [](const TopoDS_Shape &candidate) -> SelfCheck {
            try {
                const TopoDS_Shape copy = BRepBuilderAPI_Copy(candidate).Shape();
                BOPAlgo_ArgumentAnalyzer bop;
                bop.SetShape1(copy);
                bop.ArgumentTypeMode() = Standard_False;
                bop.SelfInterMode() = Standard_True;
                bop.SmallEdgeMode() = Standard_False;
                bop.RebuildFaceMode() = Standard_False;
                bop.ContinuityMode() = Standard_False;
                bop.TangentMode() = Standard_False;
                bop.MergeVertexMode() = Standard_False;
                bop.MergeEdgeMode() = Standard_False;
                bop.CurveOnSurfaceMode() = Standard_False;
                bop.SetRunParallel(Standard_True);
                M3DDeadlineProgress *deadline =
                    new M3DDeadlineProgress(kM3DKernelDeadlineSeconds);
                Handle(Message_ProgressIndicator) progress(deadline);
                bop.Perform(progress->Start());
                if (deadline->Fired()) return SelfCheck::kCheckFailed;
                return bop.HasFaulty() ? SelfCheck::kIntersects : SelfCheck::kClean;
            } catch (const Standard_Failure &) {
                return SelfCheck::kCheckFailed;
            }
        };

        const SelfCheck initialCheck = checkSelfIntersection(single);
        if (initialCheck == SelfCheck::kCheckFailed && usedRuled) {
            // Only fail closed on ruled/filled walls so existing planar Move/Scale/Draft
            // edits are not rejected if the analyzer times out on a large body.
            M3DSetStatus(status, OCCTOpCodeInvalidResult,
                          @"face deform: self-intersection check could not complete");
            return nil;
        }
        if (initialCheck == SelfCheck::kIntersects) {
            TopoDS_Shape trimmed;
            try {
                TopTools_ListOfShape faceArgs;
                std::vector<TopoDS_Face> sourceFaces;
                for (TopExp_Explorer ex(single, TopAbs_FACE); ex.More(); ex.Next()) {
                    const TopoDS_Face f = TopoDS::Face(ex.Current());
                    faceArgs.Append(f);
                    sourceFaces.push_back(f);
                }
                if (!faceArgs.IsEmpty()) {
                    BOPAlgo_MakerVolume mv;
                    mv.SetNonDestructive(Standard_True);
                    mv.SetArguments(faceArgs);
                    mv.SetIntersect(Standard_True);
                    mv.SetRunParallel(Standard_True);
                    mv.SetFuzzyValue(std::max(1e-6, tolerance * 0.5));
                    M3DDeadlineProgress *deadline =
                        new M3DDeadlineProgress(kM3DKernelDeadlineSeconds);
                    Handle(Message_ProgressIndicator) progress(deadline);
                    mv.Perform(progress->Start());
                    if (!deadline->Fired() && !mv.HasErrors() && !mv.Shape().IsNull()) {
                        std::vector<TopoDS_Shape> orientedMatches;
                        for (TopExp_Explorer sx(mv.Shape(), TopAbs_SOLID); sx.More(); sx.Next()) {
                            const TopoDS_Shape cand = sx.Current();
                            if (M3DVolume(cand) <= 1e-6) continue;
                            // Score outward face orientation against the source faces
                            // this solid's faces lie on (never select by volume/size).
                            int aligned = 0;
                            int inverted = 0;
                            for (const TopoDS_Face &src : sourceFaces) {
                                const gp_Vec srcN = midNormal(src);
                                if (srcN.Magnitude() < 1e-9) continue;
                                gp_Vec srcUnit = srcN.Normalized();
                                if (src.Orientation() == TopAbs_REVERSED) srcUnit.Reverse();
                                const TopTools_ListOfShape &modified = mv.Modified(src);
                                TopTools_ListOfShape images;
                                if (modified.IsEmpty()) {
                                    images.Append(src);
                                } else {
                                    for (const TopoDS_Shape &m : modified) {
                                        images.Append(m);
                                    }
                                }
                                for (const TopoDS_Shape &mf : images) {
                                    if (mf.ShapeType() != TopAbs_FACE) continue;
                                    // Check if `mf` belongs to `cand`.
                                    bool inCand = false;
                                    TopoDS_Face candFace;
                                    for (TopExp_Explorer fx(cand, TopAbs_FACE); fx.More(); fx.Next()) {
                                        if (fx.Current().IsSame(mf)) {
                                            inCand = true;
                                            candFace = TopoDS::Face(fx.Current());
                                            break;
                                        }
                                    }
                                    if (!inCand) continue;
                                    const gp_Vec candN = midNormal(candFace);
                                    if (candN.Magnitude() < 1e-9) continue;
                                    gp_Vec candUnit = candN.Normalized();
                                    if (candFace.Orientation() == TopAbs_REVERSED) candUnit.Reverse();
                                    const double dot = srcUnit.Dot(candUnit);
                                    if (dot > 0.5) aligned++;
                                    else if (dot < -0.5) inverted++;
                                }
                            }
                            if (aligned >= 2 && inverted == 0) {
                                orientedMatches.push_back(cand);
                            }
                        }
                        if (orientedMatches.size() == 1) {
                            const TopoDS_Shape healed = M3DHealAndValidate(orientedMatches[0]);
                            int trimSolids = 0;
                            const TopoDS_Shape trimSingle = healed.IsNull()
                                ? TopoDS_Shape() : M3DExtractSingleSolid(healed, trimSolids);
                            if (!trimSingle.IsNull() &&
                                M3DVolume(trimSingle) > 1e-9 &&
                                checkSelfIntersection(trimSingle) == SelfCheck::kClean) {
                                trimmed = trimSingle;
                            }
                        }
                    }
                }
            } catch (const Standard_Failure &) {
                trimmed.Nullify();
            }
            if (trimmed.IsNull()) {
                M3DSetStatus(status, OCCTOpCodeInvalidResult,
                              @"The shape would pass through itself at this angle.");
                return nil;
            }
            single = trimmed;
        }
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        OCCTShape *out = [OCCTShape new];
        out->_shape = single;
        return out;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

// A fillet's approximated B-spline faces carry C0 knots, and C0 edge curves,
// where the rolling ball crosses from one support face to the next: tangent
// in fact, C0 by knot multiplicity. BRepOffset refuses any C0 geometry before
// it tries a join (BRepOffset_C0Geometry), so a body could not be shelled once
// a fillet ran over a curved junction (18.23's pipe on its dome, 2026-09-16).
// Splitting at those knots leaves every piece C1 without moving a point.
// Null when nothing needed splitting or the split failed.
static TopoDS_Shape M3DSplitAtC0(const TopoDS_Shape &shape,
                                  Handle(BRepTools_History) &history) {
    try {
        ShapeUpgrade_ShapeDivideContinuity divide(shape);
        divide.SetBoundaryCriterion(GeomAbs_C1);
        divide.SetPCurveCriterion(GeomAbs_C1);
        divide.SetSurfaceCriterion(GeomAbs_C1);
        divide.Perform();
        if (!divide.Status(ShapeExtend_DONE)) return TopoDS_Shape();
        history = divide.GetContext()->History();
        return divide.Result();
    } catch (...) {
        return TopoDS_Shape();
    }
}

// The offset of a split body comes back with edges whose SameRange flag is
// wrong (invalidSameRangeFlag, 18.23's pipe shell). ShapeFix repairs that
// too, but it rebuilds every face and the ancestry with them; setting the
// flags in place keeps both. Only on edges the offset made: the rest are
// shared with the stored body.
static void M3DSetSameRangeOnNewEdges(const TopoDS_Shape &built, const TopoDS_Shape &input) {
    TopTools_IndexedMapOfShape inputEdges;
    TopExp::MapShapes(input, TopAbs_EDGE, inputEdges);
    TopTools_IndexedMapOfShape builtEdges;
    TopExp::MapShapes(built, TopAbs_EDGE, builtEdges);
    for (Standard_Integer i = 1; i <= builtEdges.Extent(); ++i) {
        if (inputEdges.Contains(builtEdges(i))) continue;
        try { BRepLib::SameRange(TopoDS::Edge(builtEdges(i))); } catch (...) {}
    }
}

// The pieces a face or edge became through `history`: itself when untouched,
// nothing when removed.
static std::vector<TopoDS_Shape> M3DImagesThrough(const Handle(BRepTools_History) &history,
                                                   const TopoDS_Shape &shape) {
    std::vector<TopoDS_Shape> out;
    if (history.IsNull()) return {shape};
    try {
        if (history->IsRemoved(shape)) return out;
        const TopTools_ListOfShape &images = history->Modified(shape);
        for (TopTools_ListIteratorOfListOfShape it(images); it.More(); it.Next()) {
            if (it.Value().ShapeType() < shape.ShapeType()) {
                for (TopExp_Explorer ex(it.Value(), shape.ShapeType()); ex.More(); ex.Next()) {
                    out.push_back(ex.Current());
                }
            } else {
                out.push_back(it.Value());
            }
        }
    } catch (...) {
        out.clear();
    }
    if (out.empty()) out.push_back(shape);
    return out;
}

// M3DCollectMakerHistory for a maker that ran on a split copy of `input`
// (M3DSplitAtC0). Rows still name the input's own faces and edges: a piece
// is modified from its source, and whatever the maker made of a piece is
// credited to the source.
static void M3DCollectMakerHistoryThrough(BRepBuilderAPI_MakeShape &builder,
                                           const TopoDS_Shape &input,
                                           const Handle(BRepTools_History) &split,
                                           std::vector<M3DHistEdge> &edges) {
    const struct { TopAbs_ShapeEnum type; int32_t kind; } kinds[] = {
        {TopAbs_FACE, 0}, {TopAbs_EDGE, 1}};
    for (const auto &k : kinds) {
        TopTools_IndexedMapOfShape map;
        TopExp::MapShapes(input, k.type, map);
        for (Standard_Integer i = 1; i <= map.Extent(); ++i) {
            for (const TopoDS_Shape &piece : M3DImagesThrough(split, map(i))) {
                if (!piece.IsSame(map(i))) {
                    edges.push_back({piece, 0, k.kind, (int32_t)i, 1});
                }
                for (int32_t relation : {1, 2}) {
                    try {
                        const TopTools_ListOfShape &list = relation == 1
                            ? builder.Modified(piece) : builder.Generated(piece);
                        for (TopTools_ListIteratorOfListOfShape it(list);
                             it.More(); it.Next()) {
                            edges.push_back({it.Value(), 0, k.kind, (int32_t)i, relation});
                        }
                    } catch (...) {
                        // No history for this piece.
                    }
                }
            }
        }
    }
}

// M3DCollectMakerHistory for a maker that ran on a BRepTools_Modifier copy of
// `input`. Unmodified faces of the copy have new TShapes, so emit each copy
// piece as relation 1 from `input`'s index first, then builder Modified /
// Generated images from that piece.
static void M3DCollectMakerHistoryThroughCopy(BRepBuilderAPI_MakeShape &builder,
                                               const TopoDS_Shape &input,
                                               BRepTools_Modifier &copier,
                                               std::vector<M3DHistEdge> &edges) {
    const struct { TopAbs_ShapeEnum type; int32_t kind; } kinds[] = {
        {TopAbs_FACE, 0}, {TopAbs_EDGE, 1}};
    for (const auto &k : kinds) {
        TopTools_IndexedMapOfShape map;
        TopExp::MapShapes(input, k.type, map);
        for (Standard_Integer i = 1; i <= map.Extent(); ++i) {
            TopoDS_Shape piece;
            try { piece = copier.ModifiedShape(map(i)); } catch (...) { continue; }
            if (piece.IsNull()) continue;
            edges.push_back({piece, 0, k.kind, (int32_t)i, 1});
            for (int32_t relation : {1, 2}) {
                try {
                    const TopTools_ListOfShape &list = relation == 1
                        ? builder.Modified(piece) : builder.Generated(piece);
                    for (TopTools_ListIteratorOfListOfShape it(list);
                         it.More(); it.Next()) {
                        edges.push_back({it.Value(), 0, k.kind, (int32_t)i, relation});
                    }
                } catch (...) {
                    // No history for this piece.
                }
            }
        }
    }
}

/// Inward: `input` minus its shrunken copy `inner`. Outward: the grown
/// copy minus `input`. Non-destructive, like booleanOfShape: a default cut
/// writes pcurves onto the input's edges in place (24 on 18.23's filleted
/// body, 2026-09-17), and the input is the stored body undo snapshots share.
static bool M3DShellCutHollow(const TopoDS_Shape &input,
                              const TopoDS_Shape &inner,
                              bool outward,
                              OCCTOpStatus *status,
                              TopoDS_Shape &built) {
    TopTools_ListOfShape cutArgs, cutTools;
    cutArgs.Append(outward ? inner : input);
    cutTools.Append(outward ? input : inner);
    BRepAlgoAPI_Cut cut;
    cut.SetArguments(cutArgs);
    cut.SetTools(cutTools);
    cut.SetNonDestructive(Standard_True);
    M3DConfigureBoolean(cut);
    M3DDeadlineProgress *deadline = new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
    Handle(Message_ProgressIndicator) progress(deadline);
    cut.Build(progress->Start());
    if (deadline->Fired()) {
        M3DSetStatus(status, OCCTOpCodeTimedOut,
                      @"the operation exceeded the kernel deadline");
        return false;
    }
    if (!cut.IsDone() || cut.HasErrors()) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      @"hollowing failed on this shape");
        return false;
    }
    built = cut.Shape();
    return true;
}

struct M3DOpenPlane {
    gp_Pnt origin;
    gp_Dir normal;
};

static std::vector<M3DOpenPlane> M3DCollectOpenPlanes(const TopTools_ListOfShape &openFaces) {
    std::vector<M3DOpenPlane> planes;
    for (TopTools_ListIteratorOfListOfShape it(openFaces); it.More(); it.Next()) {
        const TopoDS_Face face = TopoDS::Face(it.Value());
        BRepAdaptor_Surface surf(face, Standard_False);
        if (surf.GetType() != GeomAbs_Plane) continue;
        const gp_Pln pln = surf.Plane();
        gp_Dir n = pln.Axis().Direction();
        if (face.Orientation() == TopAbs_REVERSED) n.Reverse();
        planes.push_back({pln.Location(), n});
    }
    return planes;
}

static bool M3DIsFaceInOpenPlane(const TopoDS_Face &face,
                                 const std::vector<M3DOpenPlane> &openPlanes) {
    BRepAdaptor_Surface surf(face, Standard_False);
    if (surf.GetType() != GeomAbs_Plane) return false;
    const gp_Pln pln = surf.Plane();
    const gp_Dir fn = pln.Axis().Direction();
    const gp_Pnt fp = pln.Location();
    for (const M3DOpenPlane &op : openPlanes) {
        if (fabs(fn.Dot(op.normal)) > 1.0 - 1.0e-4 &&
            fabs(gp_Vec(op.origin, fp).Dot(gp_Vec(op.normal))) < 1.0e-3) {
            return true;
        }
    }
    return false;
}

static TopTools_ListOfShape M3DCollectOffsetFaces(const TopoDS_Shape &built,
                                                  const TopoDS_Shape &offsetInput,
                                                  const std::vector<M3DOpenPlane> &openPlanes) {
    TopTools_MapOfShape inputFaces;
    for (TopExp_Explorer ex(offsetInput, TopAbs_FACE); ex.More(); ex.Next()) {
        inputFaces.Add(ex.Current());
    }
    TopTools_ListOfShape offsetFaces;
    TopTools_MapOfShape seen;
    for (TopExp_Explorer ex(built, TopAbs_FACE); ex.More(); ex.Next()) {
        const TopoDS_Face face = TopoDS::Face(ex.Current());
        if (inputFaces.Contains(face) || seen.Contains(face)) continue;
        if (M3DIsFaceInOpenPlane(face, openPlanes)) continue;
        seen.Add(face);
        offsetFaces.Append(face);
    }
    return offsetFaces;
}

static bool M3DShellHasLip(const TopoDS_Shape &input,
                           const TopTools_ListOfShape &offsetFaces,
                           const std::vector<M3DOpenPlane> &openPlanes) {
    if (openPlanes.empty() || offsetFaces.IsEmpty()) return false;
    BRepClass3d_SolidClassifier classifier(input);
    for (TopTools_ListIteratorOfListOfShape it(offsetFaces); it.More(); it.Next()) {
        if (M3DIsThreadCancelled()) return false;
        const TopoDS_Face face = TopoDS::Face(it.Value());
        Bnd_Box box;
        BRepBndLib::AddOptimal(face, box, Standard_True, Standard_False);
        if (box.IsVoid()) continue;
        Standard_Real xmin, ymin, zmin, xmax, ymax, zmax;
        box.Get(xmin, ymin, zmin, xmax, ymax, zmax);
        const gp_Pnt corners[8] = {
            gp_Pnt(xmin, ymin, zmin), gp_Pnt(xmax, ymin, zmin),
            gp_Pnt(xmin, ymax, zmin), gp_Pnt(xmax, ymax, zmin),
            gp_Pnt(xmin, ymin, zmax), gp_Pnt(xmax, ymin, zmax),
            gp_Pnt(xmin, ymax, zmax), gp_Pnt(xmax, ymax, zmax),
        };
        std::vector<M3DOpenPlane> candidatePlanes;
        for (const M3DOpenPlane &op : openPlanes) {
            double maxHeight = -std::numeric_limits<double>::infinity();
            for (const gp_Pnt &c : corners) {
                const double h = gp_Vec(op.origin, c).Dot(gp_Vec(op.normal));
                if (h > maxHeight) maxHeight = h;
            }
            if (maxHeight > 1.0e-3) candidatePlanes.push_back(op);
        }
        if (candidatePlanes.empty()) continue;

        auto isOutsideLip = [&](const gp_Pnt &p) -> bool {
            bool above = false;
            for (const M3DOpenPlane &op : candidatePlanes) {
                if (gp_Vec(op.origin, p).Dot(gp_Vec(op.normal)) > 1.0e-3) {
                    above = true;
                    break;
                }
            }
            if (!above) return false;
            try {
                classifier.Perform(p, 1.0e-4);
                return classifier.State() == TopAbs_OUT;
            } catch (...) {
                return false;
            }
        };

        // Check triangulation nodes first when available.
        TopLoc_Location loc;
        const Handle(Poly_Triangulation) tri = BRep_Tool::Triangulation(face, loc);
        if (!tri.IsNull()) {
            const gp_Trsf trsf = loc.Transformation();
            for (Standard_Integer i = 1; i <= tri->NbNodes(); ++i) {
                const gp_Pnt p = tri->Node(i).Transformed(trsf);
                if (isOutsideLip(p)) return true;
            }
        }

        // Sample a bounded UV grid filtered by face classification.
        BRepAdaptor_Surface surf(face, Standard_False);
        const double u0 = surf.FirstUParameter(), u1 = surf.LastUParameter();
        const double v0 = surf.FirstVParameter(), v1 = surf.LastVParameter();
        if (std::isfinite(u0) && std::isfinite(u1) && std::isfinite(v0) && std::isfinite(v1)) {
            constexpr int kGrid = 10;
            BRepClass_FaceClassifier fclass;
            for (int iu = 0; iu <= kGrid; ++iu) {
                const double u = u0 + (u1 - u0) * (double(iu) / double(kGrid));
                for (int iv = 0; iv <= kGrid; ++iv) {
                    const double v = v0 + (v1 - v0) * (double(iv) / double(kGrid));
                    fclass.Perform(face, gp_Pnt2d(u, v), 1.0e-6);
                    if (fclass.State() != TopAbs_IN && fclass.State() != TopAbs_ON) continue;
                    const gp_Pnt p = surf.Value(u, v);
                    if (isOutsideLip(p)) return true;
                }
            }
        }

        // Sample along edges in case a narrow lip sits near a boundary.
        for (TopExp_Explorer ex(face, TopAbs_EDGE); ex.More(); ex.Next()) {
            BRepAdaptor_Curve curve(TopoDS::Edge(ex.Current()));
            const double t0 = curve.FirstParameter(), t1 = curve.LastParameter();
            if (!std::isfinite(t0) || !std::isfinite(t1)) continue;
            constexpr int kSamples = 16;
            for (int i = 0; i <= kSamples; ++i) {
                const double t = t0 + (t1 - t0) * (double(i) / double(kSamples));
                if (isOutsideLip(curve.Value(t))) return true;
            }
        }
    }
    return false;
}

static bool M3DShellTrimLip(const TopoDS_Shape &input,
                            const TopoDS_Shape &offsetInput,
                            const TopTools_ListOfShape &offsetOpenFaces,
                            const TopTools_ListOfShape &offsetFaces,
                            const std::vector<M3DOpenPlane> &openPlanes,
                            BRepOffsetAPI_MakeThickSolid &made,
                            const Handle(BRepTools_History) &splitHistory,
                            bool wantHistory,
                            OCCTOpStatus *status,
                            TopoDS_Shape &built,
                            std::vector<M3DHistEdge> &histEdges) {
    if (M3DIsThreadCancelled()) {
        M3DSetStatus(status, OCCTOpCodeTimedOut,
                     @"the operation exceeded the kernel deadline");
        return false;
    }

    // 3a. Split the offset body with the offset-created faces.
    TopTools_ListOfShape splitArgs;
    splitArgs.Append(offsetInput);
    BRepAlgoAPI_Splitter splitter;
    splitter.SetArguments(splitArgs);
    splitter.SetTools(offsetFaces);
    splitter.SetNonDestructive(Standard_True);
    splitter.SetRunParallel(Standard_False);
    M3DDeadlineProgress *splitDeadline = new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
    Handle(Message_ProgressIndicator) splitProgress(splitDeadline);
    splitter.Build(splitProgress->Start());
    if (splitDeadline->Fired()) {
        M3DSetStatus(status, OCCTOpCodeTimedOut,
                     @"the operation exceeded the kernel deadline");
        return false;
    }
    if (!splitter.IsDone() || splitter.HasErrors()) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                     @"the wall thickness is out of range for this shape");
        return false;
    }

    // 3b. Partition wall vs cavity solids.
    TopTools_MapOfShape openFaceSet;
    for (TopTools_ListIteratorOfListOfShape it(offsetOpenFaces); it.More(); it.Next()) {
        openFaceSet.Add(it.Value());
    }
    TopTools_MapOfShape nonOpenWallFaces;
    for (TopExp_Explorer ex(offsetInput, TopAbs_FACE); ex.More(); ex.Next()) {
        const TopoDS_Shape &f = ex.Current();
        if (openFaceSet.Contains(f)) continue;
        nonOpenWallFaces.Add(f);
        try {
            const TopTools_ListOfShape &mods = splitter.Modified(f);
            for (TopTools_ListIteratorOfListOfShape it(mods); it.More(); it.Next()) {
                nonOpenWallFaces.Add(it.Value());
            }
        } catch (...) {}
    }

    struct CavityPiece {
        TopoDS_Shape solid;
        double volume;
    };
    std::vector<CavityPiece> candidates;
    double maxVol = 0.0;
    for (TopExp_Explorer ex(splitter.Shape(), TopAbs_SOLID); ex.More(); ex.Next()) {
        const TopoDS_Shape &solid = ex.Current();
        bool isWall = false;
        for (TopExp_Explorer fex(solid, TopAbs_FACE); fex.More(); fex.Next()) {
            if (nonOpenWallFaces.Contains(fex.Current())) {
                isWall = true;
                break;
            }
        }
        if (isWall) continue;
        const double vol = M3DVolume(solid);
        if (vol <= 0.0) continue;
        if (vol > maxVol) maxVol = vol;
        candidates.push_back({solid, vol});
    }

    // 3c. Drop cavity slivers smaller than 1e-3 of the largest cavity piece.
    TopTools_ListOfShape cavityTools;
    for (const CavityPiece &piece : candidates) {
        if (piece.volume >= 1.0e-3 * maxVol) {
            cavityTools.Append(piece.solid);
        }
    }
    if (cavityTools.IsEmpty()) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                     @"the wall thickness is out of range for this shape");
        return false;
    }

    // 3d. Cut the cavity out of the ORIGINAL input (never the C0-split copy).
    TopTools_ListOfShape cutArgs;
    cutArgs.Append(input);
    BRepAlgoAPI_Cut cut;
    cut.SetArguments(cutArgs);
    cut.SetTools(cavityTools);
    cut.SetNonDestructive(Standard_True);
    M3DConfigureBoolean(cut);
    M3DDeadlineProgress *cutDeadline = new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
    Handle(Message_ProgressIndicator) cutProgress(cutDeadline);
    cut.Build(cutProgress->Start());
    if (cutDeadline->Fired()) {
        M3DSetStatus(status, OCCTOpCodeTimedOut,
                     @"the operation exceeded the kernel deadline");
        return false;
    }
    if (!cut.IsDone() || cut.HasErrors()) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                     @"the wall thickness is out of range for this shape");
        return false;
    }

    // 3e. Accept only a single valid solid with 0 < volume < input volume and no lip.
    int solidCount = 0;
    const TopoDS_Shape single = M3DExtractSingleSolid(cut.Shape(), solidCount);
    if (solidCount != 1 || single.IsNull()) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                     @"the wall thickness is out of range for this shape");
        return false;
    }
    if (!BRepCheck_Analyzer(single, Standard_True).IsValid()) {
        M3DSetStatus(status, OCCTOpCodeInvalidResult,
                     @"the shelled solid failed validity checking");
        return false;
    }
    const double inputVol = M3DVolume(input);
    const double outVol = M3DVolume(single);
    if (!(outVol > 0.0 && outVol < inputVol)) {
        M3DSetStatus(status, OCCTOpCodeInvalidResult,
                     @"the shell removed no material");
        return false;
    }
    const TopTools_ListOfShape finalNewFaces = M3DCollectOffsetFaces(single, input, openPlanes);
    if (M3DShellHasLip(input, finalNewFaces, openPlanes)) {
        M3DSetStatus(status, OCCTOpCodeInvalidResult,
                     @"the wall thickness is out of range for this shape");
        return false;
    }

    built = single;
    if (wantHistory) {
        histEdges.clear();
        // Outer faces/edges from the Cut's history against the original input.
        M3DCollectMakerHistory(cut, {input}, histEdges);

        // Chain inner faces/edges: input -> split piece -> offset Modified/Generated
        // -> splitter Modified -> cut Modified.
        TopTools_MapOfShape offsetFaceSet;
        for (TopTools_ListIteratorOfListOfShape it(offsetFaces); it.More(); it.Next()) {
            offsetFaceSet.Add(it.Value());
        }
        auto chainThrough = [](BRepBuilderAPI_MakeShape &op,
                               const TopoDS_Shape &shape) -> std::vector<TopoDS_Shape> {
            std::vector<TopoDS_Shape> out;
            try {
                const TopTools_ListOfShape &mods = op.Modified(shape);
                for (TopTools_ListIteratorOfListOfShape it(mods); it.More(); it.Next()) {
                    out.push_back(it.Value());
                }
            } catch (...) {}
            if (out.empty()) out.push_back(shape);
            return out;
        };

        const struct { TopAbs_ShapeEnum type; int32_t kind; } kinds[] = {
            {TopAbs_FACE, 0}, {TopAbs_EDGE, 1}};
        for (const auto &k : kinds) {
            TopTools_IndexedMapOfShape map;
            TopExp::MapShapes(input, k.type, map);
            for (Standard_Integer i = 1; i <= map.Extent(); ++i) {
                for (const TopoDS_Shape &piece : M3DImagesThrough(splitHistory, map(i))) {
                    for (int32_t relation : {1, 2}) {
                        try {
                            const TopTools_ListOfShape &madeList = relation == 1
                                ? made.Modified(piece) : made.Generated(piece);
                            for (TopTools_ListIteratorOfListOfShape it(madeList);
                                 it.More(); it.Next()) {
                                const TopoDS_Shape &offShape = it.Value();
                                if (k.kind == 0 && !offsetFaceSet.Contains(offShape)) continue;
                                for (const TopoDS_Shape &splitShape : chainThrough(splitter, offShape)) {
                                    for (const TopoDS_Shape &cutShape : chainThrough(cut, splitShape)) {
                                        histEdges.push_back({cutShape, 0, k.kind, (int32_t)i, relation});
                                    }
                                }
                            }
                        } catch (...) {}
                    }
                }
            }
        }
    }
    return true;
}

/// Round corners: arc joins (OCCT's default), with the C0-split and
/// intersection-join retries. Fills `built` (and `histEdges` when
/// `wantHistory`), or sets `status` and returns false.
static bool M3DShellBuildRound(const TopoDS_Shape &input,
                               const TopTools_ListOfShape &openFaces,
                               double offset,
                               bool outward,
                               bool wantHistory,
                               OCCTOpStatus *status,
                               TopoDS_Shape &built,
                               std::vector<M3DHistEdge> &histEdges) {
    if (openFaces.IsEmpty()) {
        // Fully-enclosed hollow: offset the solid and SUBTRACT the smaller
        // from the larger. (ByJoin with an empty closing-face list hands
        // back the original solid, and MakeThickSolidBySimple refuses a
        // closed solid outright.)
        BRepOffsetAPI_MakeOffsetShape off;
        off.PerformByJoin(input, offset, 1.0e-3);
        BRepOffsetAPI_MakeOffsetShape offSplit;
        BRepOffsetAPI_MakeOffsetShape *offMade =
            (off.IsDone() && !off.Shape().IsNull()) ? &off : nullptr;
        int offCode = -1;
        if (offMade == nullptr) {
            try { offCode = (int)off.MakeOffset().Error(); } catch (...) {}
        }
        // The same C0 split as the open shell below.
        if (offMade == nullptr && offCode == (int)BRepOffset_C0Geometry) {
            Handle(BRepTools_History) splitHistory;
            const TopoDS_Shape split = M3DSplitAtC0(input, splitHistory);
            if (!split.IsNull()) {
                try {
                    offSplit.PerformByJoin(split, offset, 1.0e-3);
                    if (offSplit.IsDone() && !offSplit.Shape().IsNull()) {
                        offMade = &offSplit;
                        M3DSetSameRangeOnNewEdges(offSplit.Shape(), input);
                    }
                } catch (...) {
                    offMade = nullptr;
                }
            }
        }
        if (offMade == nullptr) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the wall thickness is out of range for this shape");
            return false;
        }
        int innerSolids = 0;
        TopoDS_Shape inner = M3DExtractSingleSolid(offMade->Shape(), innerSolids);
        if (inner.IsNull()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the wall thickness is out of range for this shape");
            return false;
        }
        return M3DShellCutHollow(input, inner, outward, status, built);
    }
    BRepOffsetAPI_MakeThickSolid mk;
    mk.MakeThickSolidByJoin(input, openFaces, offset, 1.0e-3);
    // Arc joins are OCCT's default and the robust choice on analytic
    // walls; a B-spline wall (a revolved traced profile) can fail
    // them and still offset with INTERSECTION joins. Try those
    // before refusing.
    BRepOffsetAPI_MakeThickSolid mkIntersection;
    BRepOffsetAPI_MakeThickSolid *made = mk.IsDone() ? &mk : nullptr;
    int code = -1;
    if (made == nullptr) {
        try { code = (int)mk.MakeOffset().Error(); } catch (...) {}
    }
    // A fillet's B-spline faces refuse every join (C0Geometry): split
    // the body where they are C0 and retry with arc joins. Intersection
    // joins on the split body did not heal (18.23, 2026-09-16).
    BRepOffsetAPI_MakeThickSolid mkSplit;
    TopoDS_Shape split;
    Handle(BRepTools_History) splitHistory;
    NSString *retryNote = @"";
    if (made == nullptr && code == (int)BRepOffset_C0Geometry) {
        split = M3DSplitAtC0(input, splitHistory);
        if (!split.IsNull()) {
            TopTools_ListOfShape splitOpenFaces;
            for (TopTools_ListIteratorOfListOfShape it(openFaces); it.More(); it.Next()) {
                for (const TopoDS_Shape &piece : M3DImagesThrough(splitHistory, it.Value())) {
                    splitOpenFaces.Append(piece);
                }
            }
            // The refusal names the retry's own failure: reporting
            // the first C0Geometry sent readers after C0 faces the
            // split had already removed (18.23, 2026-09-17).
            try {
                mkSplit.MakeThickSolidByJoin(split, splitOpenFaces, offset, 1.0e-3);
                if (mkSplit.IsDone()) {
                    made = &mkSplit;
                } else {
                    code = (int)mkSplit.MakeOffset().Error();
                    retryNote = @", after splitting its C0 faces";
                }
            } catch (Standard_Failure &e) {
                made = nullptr;
                code = -2;
                NSString *what = [@(e.GetMessageString()) stringByTrimmingCharactersInSet:
                                  [NSCharacterSet whitespaceCharacterSet]];
                if (what.length > 0) retryNote = [@": " stringByAppendingString:what];
            } catch (...) {
                made = nullptr;
                code = -2;
            }
        }
    }
    if (made == nullptr && split.IsNull()) {
        try {
            mkIntersection.MakeThickSolidByJoin(
                input, openFaces, offset, 1.0e-3, BRepOffset_Skin,
                Standard_True, Standard_False, GeomAbs_Intersection);
            if (mkIntersection.IsDone()) made = &mkIntersection;
        } catch (...) {
            made = nullptr;
        }
    }
    if (made == nullptr) {
        // Say WHY: BRepOffset's own error code, so a refusal on a
        // curved wall can be told apart from a wall eating the body.
        static const char *const kOffsetErrors[] = {
            "NoError", "UnknownError", "BadNormalsOnGeometry",
            "C0Geometry", "NullOffset", "NotConnectedShell",
            "CannotTrimEdges", "CannotFuseVertices", "CannotExtentEdge",
            "UserBreak", "MixedConnectivity"};
        const char *name = (code >= 0 && code < 11) ? kOffsetErrors[code] : "?";
        M3DSetStatus(status, OCCTOpCodeKernelRefused, code == -2
            ? [NSString stringWithFormat:@"the wall thickness is out of range for this shape (OCCT offset threw after splitting its C0 faces%@)", retryNote]
            : [NSString stringWithFormat:@"the wall thickness is out of range for this shape (OCCT offset: %s%@)", name, retryNote]);
        return false;
    }
    built = made->Shape();
    if (made == &mkSplit) M3DSetSameRangeOnNewEdges(built, input);
    if (!outward && !openFaces.IsEmpty()) {
        const std::vector<M3DOpenPlane> openPlanes = M3DCollectOpenPlanes(openFaces);
        const TopoDS_Shape &offsetInput = (made == &mkSplit) ? split : input;
        const TopTools_ListOfShape offsetFaces = M3DCollectOffsetFaces(built, offsetInput, openPlanes);
        const bool hasLip = M3DShellHasLip(input, offsetFaces, openPlanes);
        if (M3DIsThreadCancelled()) {
            M3DSetStatus(status, OCCTOpCodeTimedOut,
                         @"the operation exceeded the kernel deadline");
            return false;
        }
        if (hasLip) {
            TopTools_ListOfShape offsetOpenFaces;
            if (made == &mkSplit) {
                for (TopTools_ListIteratorOfListOfShape it(openFaces); it.More(); it.Next()) {
                    for (const TopoDS_Shape &piece : M3DImagesThrough(splitHistory, it.Value())) {
                        offsetOpenFaces.Append(piece);
                    }
                }
            } else {
                offsetOpenFaces = openFaces;
            }
            return M3DShellTrimLip(input, offsetInput, offsetOpenFaces, offsetFaces,
                                   openPlanes, *made, splitHistory, wantHistory,
                                   status, built, histEdges);
        }
    }
    // Harvest before the maker dies with this scope.
    if (wantHistory) {
        if (made == &mkSplit) {
            M3DCollectMakerHistoryThrough(*made, input, splitHistory, histEdges);
        } else {
            M3DCollectMakerHistory(*made, {input}, histEdges);
        }
    }
    return true;
}

/// Sharp corners: GeomAbs_Intersection joins, so the offset faces are
/// extended until they meet instead of being joined by arcs. No retries:
/// the caller decides what a refusal means.
static bool M3DShellBuildSharp(const TopoDS_Shape &input,
                               const TopTools_ListOfShape &openFaces,
                               double offset,
                               bool outward,
                               bool wantHistory,
                               OCCTOpStatus *status,
                               TopoDS_Shape &built,
                               std::vector<M3DHistEdge> &histEdges) {
    if (openFaces.IsEmpty()) {
        BRepOffsetAPI_MakeOffsetShape off;
        off.PerformByJoin(input, offset, 1.0e-3, BRepOffset_Skin,
                          Standard_True, Standard_False, GeomAbs_Intersection);
        if (!off.IsDone() || off.Shape().IsNull()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the wall thickness is out of range for this shape");
            return false;
        }
        int innerSolids = 0;
        TopoDS_Shape inner = M3DExtractSingleSolid(off.Shape(), innerSolids);
        if (inner.IsNull()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the wall thickness is out of range for this shape");
            return false;
        }
        return M3DShellCutHollow(input, inner, outward, status, built);
    }
    BRepOffsetAPI_MakeThickSolid mk;
    mk.MakeThickSolidByJoin(input, openFaces, offset, 1.0e-3, BRepOffset_Skin,
                            Standard_True, Standard_False, GeomAbs_Intersection);
    if (!mk.IsDone()) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      @"the wall thickness is out of range for this shape");
        return false;
    }
    built = mk.Shape();
    if (!outward && !openFaces.IsEmpty()) {
        const std::vector<M3DOpenPlane> openPlanes = M3DCollectOpenPlanes(openFaces);
        const TopTools_ListOfShape offsetFaces = M3DCollectOffsetFaces(built, input, openPlanes);
        const bool hasLip = M3DShellHasLip(input, offsetFaces, openPlanes);
        if (M3DIsThreadCancelled()) {
            M3DSetStatus(status, OCCTOpCodeTimedOut,
                         @"the operation exceeded the kernel deadline");
            return false;
        }
        if (hasLip) {
            return M3DShellTrimLip(input, input, openFaces, offsetFaces,
                                   openPlanes, mk, Handle(BRepTools_History)(),
                                   wantHistory, status, built, histEdges);
        }
    }
    // Harvest before the maker dies with this scope.
    if (wantHistory) M3DCollectMakerHistory(mk, {input}, histEdges);
    return true;
}

/// Detect whether any trimmed Geom_OffsetSurface face in `shape` passes
/// through a center of curvature (swallowtail / self-intersection fold)
/// where the offset Jacobian vanishes/reverses or both principal factors
/// flip sign. Classifies points against the face boundary lazily so valid
/// shells pay almost nothing.
static bool M3DShellHasFoldedOffset(const TopoDS_Shape &shape) {
    for (TopExp_Explorer ex(shape, TopAbs_FACE); ex.More(); ex.Next()) {
        if (M3DIsThreadCancelled()) return false;
        const TopoDS_Face face = TopoDS::Face(ex.Current());
        Handle(Geom_Surface) surf = BRep_Tool::Surface(face);
        Handle(Geom_OffsetSurface) off = Handle(Geom_OffsetSurface)::DownCast(surf);
        if (off.IsNull()) continue;
        const double d = off->Offset();
        if (std::fabs(d) <= 1.0e-9) continue;
        Handle(Geom_Surface) basis = off->BasisSurface();
        if (basis.IsNull()) continue;

        Standard_Real u0, u1, v0, v1;
        BRepTools::UVBounds(face, u0, u1, v0, v1);
        if (!std::isfinite(u0) || !std::isfinite(u1) ||
            !std::isfinite(v0) || !std::isfinite(v1)) continue;
        if (u1 - u0 <= 1.0e-9 || v1 - v0 <= 1.0e-9) continue;

        constexpr int kGrid = 24;
        GeomLProp_SLProps props(basis, 2, 1.0e-6);
        BRepClass_FaceClassifier fclass;
        for (int iu = 0; iu <= kGrid; ++iu) {
            if (M3DIsThreadCancelled()) return false;
            const double u = u0 + (u1 - u0) * (double(iu) / double(kGrid));
            for (int iv = 0; iv <= kGrid; ++iv) {
                const double v = v0 + (v1 - v0) * (double(iv) / double(kGrid));
                gp_Pnt bp, op;
                gp_Vec bdu, bdv, odu, odv;
                try {
                    basis->D1(u, v, bp, bdu, bdv);
                    off->D1(u, v, op, odu, odv);
                } catch (...) {
                    continue;
                }
                const gp_Vec bn = bdu.Crossed(bdv);
                const gp_Vec on = odu.Crossed(odv);
                const double bnMag = bn.Magnitude();
                if (bnMag <= 1.0e-12) continue;

                bool folded = (on.Dot(bn) <= 1.0e-9 * bnMag * bnMag);
                if (!folded) {
                    try {
                        props.SetParameters(u, v);
                        if (props.IsCurvatureDefined()) {
                            const double k1 = props.MinCurvature();
                            const double k2 = props.MaxCurvature();
                            const double detActual = on.Dot(bn) / (bnMag * bnMag);
                            const double detPlus = (1.0 + d * k1) * (1.0 + d * k2);
                            const double detMinus = (1.0 - d * k1) * (1.0 - d * k2);
                            if (std::fabs(detPlus - detMinus) > 1.0e-6) {
                                const double s = (std::fabs(detActual - detPlus) <=
                                                  std::fabs(detActual - detMinus)) ? 1.0 : -1.0;
                                if (1.0 + s * d * k1 <= 1.0e-6 || 1.0 + s * d * k2 <= 1.0e-6) {
                                    folded = true;
                                }
                            }
                        }
                    } catch (...) {}
                }
                if (folded) {
                    fclass.Perform(face, gp_Pnt2d(u, v), 1.0e-6);
                    if (fclass.State() == TopAbs_IN || fclass.State() == TopAbs_ON) {
                        return true;
                    }
                }
            }
        }
    }
    return false;
}

/// The shared tail of every shell attempt: single solid, heal/validate, the
/// volume-must-move check, then history. Nil (with `status`) on refusal.
static OCCTShape *M3DShellFinish(OCCTShape *sourceShape,
                                 const TopoDS_Shape &input,
                                 const TopoDS_Shape &built,
                                 const std::vector<M3DHistEdge> &histEdges,
                                 bool outward,
                                 OCCTOpStatus *status,
                                 OCCTShapeHistory *history) {
    int solidCount = 0;
    TopoDS_Shape result = M3DExtractSingleSolid(built, solidCount);
    if (result.IsNull()) result = built;
    // A drag preview may skip BRepCheck (never with history): the result is
    // wrapped NOT known-valid, so a commit validates it first.
    const bool skipValidation = M3DShouldSkipValidation() && history == nil;
    const TopoDS_Shape valid = skipValidation ? result : M3DHealAndValidate(result);
    if (valid.IsNull()) {
        M3DSetStatus(status, OCCTOpCodeInvalidResult,
                      @"the shelled solid failed validity checking");
        return nil;
    }
    bool hasFoldedOffset = false;
    M3D_GUARDED(status, "shell", hasFoldedOffset = M3DShellHasFoldedOffset(valid));
    if (M3DIsThreadCancelled()) {
        M3DSetStatus(status, OCCTOpCodeTimedOut,
                      @"the operation exceeded the kernel deadline");
        return nil;
    }
    if (hasFoldedOffset) {
        M3DSetStatus(status, OCCTOpCodeInvalidResult,
                      @"the wall thickness is out of range for this shape (offset surface self-intersects)");
        return nil;
    }
    // A shell moves material by definition: INWARD removes it, OUTWARD
    // adds it. A "hollow" whose volume went nowhere — or the wrong way —
    // is the sealed-body failure mode wearing a valid topology; refuse
    // it (docs/FREECAD_PLAYBOOK.md B2).
    const double before = M3DCachedSingleSolidVolume(sourceShape);
    const double after = M3DVolume(valid);
    if (before > 0) {
        const bool unchanged = fabs(after - before) <= before * 1e-9;
        // OUTWARD returns only the new wall (grown copy minus the
        // original), whose volume is usually LESS than the body's: the
        // old `after <= before` refused every outward wall thinner than
        // the body itself (a 1 mm wall on a 20 mm cube). An empty wall is
        // the outward failure.
        const bool wrongWay = outward ? (after <= 0) : (after >= before);
        if (unchanged || wrongWay) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult,
                          outward ? @"the shell added no material"
                                  : @"the shell removed no material");
            return nil;
        }
    }

    M3DSetStatus(status, OCCTOpCodeOK, nil);
    // Same-face survival plus whatever the thick-solid maker reported;
    // the closed-hollow branch harvests nothing, so its OUTER faces
    // inherit via the survival pass and the new inner faces stay
    // honestly unnamed.
    if (history != nil) {
        M3DFillHistory(history, histEdges, {input},
                        Handle(BRepTools_History)(), valid,
                        /*truncatedByHeal*/ !valid.IsSame(result));
    }
    if (skipValidation) return M3DNoteToleranceInputs(M3DWrapUncheckedShape(valid), {&input});
    return M3DWrapValidShape(valid);
}

static OCCTShape *M3DShellPrepared(OCCTShape *sourceShape,
                                    const TopoDS_Shape &input,
                                    const TopTools_ListOfShape &openFaces,
                                    double thickness,
                                    bool sharpCorners,
                                    OCCTOpStatus *status,
                                    OCCTShapeHistory *history) {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (sourceShape == nil || !std::isfinite(thickness) || thickness == 0.0) return nil;
    // Signed: positive hollows INWARD (the wall lies inside the original
    // surface), negative grows OUTWARD (the original surface becomes the
    // cavity) — the tutorial move for a profile whose grooves are tighter
    // than any inward wall (2026-09-02, a revolved bottle).
    const bool outward = thickness < 0;
    const double offset = outward ? fabs(thickness) : -fabs(thickness);
    const bool wantHistory = history != nil;
    M3DValidateForHistoryScope validateForHistory(wantHistory);

    if (sharpCorners) {
        OCCTShape *sharp = nil;
        // Read below, so it can't be the caller's: that one may be nil.
        OCCTOpStatus *attempt = [[OCCTOpStatus alloc] init];
        try {
            TopoDS_Shape built;
            std::vector<M3DHistEdge> histEdges;
            if (M3DShellBuildSharp(input, openFaces, offset, outward, wantHistory,
                                   attempt, built, histEdges)) {
                sharp = M3DShellFinish(sourceShape, input, built, histEdges,
                                       outward, attempt, history);
            }
        } catch (...) {
            sharp = nil;
        }
        if (sharp != nil) {
            M3DSetStatus(status, attempt.code, attempt.detail);
            return sharp;
        }
        // Cancelled or out of time says nothing about sharp corners, and
        // whoever cancelled may be waiting for the kernel: no second attempt.
        if (M3DIsThreadCancelled() || attempt.code == OCCTOpCodeTimedOut) {
            M3DSetStatus(status, OCCTOpCodeTimedOut,
                          @"the operation exceeded the kernel deadline");
            return nil;
        }
        // An inward wall's sharp/round difference is only at concave
        // corners, and today's path already shells it: never refuse what
        // shelled before. Outward, falling back would silently deliver
        // rounded corners the user did not ask for.
        if (outward) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"sharp corners can't be built at this wall on this shape; try Round");
            return nil;
        }
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    }

    TopoDS_Shape built;
    std::vector<M3DHistEdge> histEdges;
    if (!M3DShellBuildRound(input, openFaces, offset, outward, wantHistory,
                            status, built, histEdges)) {
        return nil;
    }
    return M3DShellFinish(sourceShape, input, built, histEdges, outward, status, history);
}

+ (nullable OCCTShellPlan *)prepareShellPlanForShape:(OCCTShape *)shape
                                       atWorldPoints:(NSData *)worldPoints
                                           tolerance:(double)tolerance
                                              status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || shape->_shape.IsNull()) return nil;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    const double *pts = count > 0 ? (const double *)worldPoints.bytes : NULL;
    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopoDS_Shape &input = M3DCachedInputSolid(shape);
        TopTools_ListOfShape openFaces;
        if (count > 0) {
            const TopTools_IndexedMapOfShape &faceMap = M3DCachedFaceMap(shape);
            for (Standard_Integer i : M3DNearestFaces(faceMap, pts, count, tolerance)) {
                openFaces.Append(TopoDS::Face(faceMap(i)));
            }
            if (openFaces.IsEmpty()) {
                M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                              @"no face within tolerance of the pick");
                return nil;
            }
        }
#if DEBUG
        gM3DDebugDragPlanBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        OCCTShellPlan *plan = [OCCTShellPlan new];
        plan->_shape = shape;
        plan->_input = input;
        plan->_openFaces = openFaces;
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        return plan;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTShape *)shelledShapeWithPlan:(OCCTShellPlan *)plan
                                   thickness:(double)thickness
                                sharpCorners:(BOOL)sharpCorners
                                      status:(nullable OCCTOpStatus *)status
                                     history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (plan == nil || plan->_shape == nil || !std::isfinite(thickness) || thickness == 0.0) return nil;
    try {
        return M3DShellPrepared(plan->_shape, plan->_input, plan->_openFaces,
                                thickness, sharpCorners, status, history);
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTShape *)shelledShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                           thickness:(double)thickness
                           tolerance:(double)tolerance
                        sharpCorners:(BOOL)sharpCorners
                              status:(nullable OCCTOpStatus *)status {
    return [self shelledShape:shape atWorldPoints:worldPoints
                    thickness:thickness tolerance:tolerance
                 sharpCorners:sharpCorners status:status history:nil];
}

+ (nullable OCCTShape *)shelledShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                           thickness:(double)thickness
                           tolerance:(double)tolerance
                        sharpCorners:(BOOL)sharpCorners
                              status:(nullable OCCTOpStatus *)status
                             history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || thickness == 0.0) return nil;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    const double *pts = count > 0 ? (const double *)worldPoints.bytes : NULL;

    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        // MakeThickSolid is specified for a SOLID. A body stored before
        // boolean results were normalized can still carry a one-solid
        // COMPOUND — unwrap it here so the op stays in contract.
        const TopoDS_Shape &input = M3DCachedInputSolid(shape);

        // Faces to open: those with a sample within tolerance of a picked point.
        // Empty selection => fully-enclosed hollow.
        TopTools_ListOfShape openFaces;
        if (count > 0) {
            // Nearest-wins (see M3DNearestFaces): the old rule opened every
            // face within tolerance, which on a thin plate meant picking the
            // top also opened the bottom.
            const TopTools_IndexedMapOfShape &faceMap = M3DCachedFaceMap(shape);
            for (Standard_Integer i : M3DNearestFaces(faceMap, pts, count, tolerance)) {
                openFaces.Append(TopoDS::Face(faceMap(i)));
            }
            // The caller ASKED for openings but nothing matched. Falling
            // through to the fully-enclosed branch silently sealed the body:
            // IsDone() passes, a valid closed hollow comes back, and the user
            // gets a shell with no opening and no diagnostic (2026-08-25
            // review round 4). Refuse instead, so the error surfaces.
            if (openFaces.IsEmpty()) {
                M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                              @"no face within tolerance of the pick");
                return nil;
            }
        }
        return M3DShellPrepared(shape, input, openFaces, thickness, sharpCorners,
                                status, history);
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

static double M3DShellOpenAxisBound(OCCTShape *shape,
                                    const TopTools_ListOfShape &openFaces) {
    double bmin[3], bmax[3];
    if (!M3DCachedBounds(shape, bmin, bmax)) return 0.0;
    const double span[3] = {bmax[0] - bmin[0], bmax[1] - bmin[1], bmax[2] - bmin[2]};
    const std::vector<M3DOpenPlane> openPlanes = M3DCollectOpenPlanes(openFaces);
    const gp_Dir axes[3] = {gp_Dir(1, 0, 0), gp_Dir(0, 1, 0), gp_Dir(0, 0, 1)};
    double bound = std::numeric_limits<double>::infinity();
    for (int a = 0; a < 3; ++a) {
        if (span[a] <= 0.0) continue;
        bool hasPosOpen = false;
        bool hasNegOpen = false;
        for (const M3DOpenPlane &op : openPlanes) {
            const double d = op.normal.Dot(axes[a]);
            if (d > 0.99) hasPosOpen = true;
            if (d < -0.99) hasNegOpen = true;
        }
        if (hasPosOpen && hasNegOpen) continue;
        const double axisBound = (hasPosOpen || hasNegOpen) ? span[a] : 0.5 * span[a];
        if (axisBound < bound) bound = axisBound;
    }
    if (!std::isfinite(bound) || bound <= 0.0) {
        bound = 0.5 * std::sqrt(span[0] * span[0] + span[1] * span[1] + span[2] * span[2]);
    }
    return bound > 0.0 ? bound : 0.0;
}

static double M3DEstimatedInwardShellCap(OCCTShape *shape,
                                         const TopoDS_Shape &input,
                                         const TopTools_ListOfShape &openFaces) {
    const double hiBox = M3DShellOpenAxisBound(shape, openFaces);
    if (!(hiBox > 0.0)) return 0.0;

    TopTools_MapOfShape openSet;
    for (TopTools_ListIteratorOfListOfShape it(openFaces); it.More(); it.Next()) {
        openSet.Add(it.Value());
    }

    double totalArea = 0.0;
    struct FaceArea { TopoDS_Face face; double area; };
    std::vector<FaceArea> curvedFaces;
    for (TopExp_Explorer ex(input, TopAbs_FACE); ex.More(); ex.Next()) {
        const TopoDS_Face face = TopoDS::Face(ex.Current());
        if (openSet.Contains(face)) continue;
        GProp_GProps props;
        BRepGProp::SurfaceProperties(face, props);
        const double area = props.Mass();
        if (area <= 0.0) continue;
        totalArea += area;
        BRepAdaptor_Surface adapt(face, Standard_False);
        if (adapt.GetType() != GeomAbs_Plane) {
            curvedFaces.push_back({face, area});
        }
    }

    double hiCurv = std::numeric_limits<double>::infinity();
    if (totalArea > 0.0 && !curvedFaces.empty()) {
        BRepClass3d_SolidClassifier solidClass(input);
        for (const FaceArea &fa : curvedFaces) {
            if (M3DIsThreadCancelled()) break;
            if (fa.area < 0.10 * totalArea) continue;
            const TopoDS_Face &face = fa.face;
            Handle(Geom_Surface) surf = BRep_Tool::Surface(face);
            if (surf.IsNull()) continue;

            Standard_Real u0, u1, v0, v1;
            BRepTools::UVBounds(face, u0, u1, v0, v1);
            if (!std::isfinite(u0) || !std::isfinite(u1) ||
                !std::isfinite(v0) || !std::isfinite(v1)) continue;
            if (u1 - u0 <= 1.0e-9 || v1 - v0 <= 1.0e-9) continue;

            BRepClass_FaceClassifier fclass;
            // Find an interior point to determine which side of `surf` points inward.
            double inwardSign = 0.0;
            constexpr int kProbe = 4;
            for (int iu = 1; iu < kProbe && inwardSign == 0.0; ++iu) {
                const double u = u0 + (u1 - u0) * (double(iu) / double(kProbe));
                for (int iv = 1; iv < kProbe && inwardSign == 0.0; ++iv) {
                    const double v = v0 + (v1 - v0) * (double(iv) / double(kProbe));
                    fclass.Perform(face, gp_Pnt2d(u, v), 1.0e-6);
                    if (fclass.State() != TopAbs_IN) continue;
                    gp_Pnt p; gp_Vec du, dv;
                    try { surf->D1(u, v, p, du, dv); } catch (...) { continue; }
                    gp_Vec n = du.Crossed(dv);
                    const double nMag = n.Magnitude();
                    if (nMag <= 1.0e-12) continue;
                    n /= nMag;
                    const double eps = std::max(1.0e-3, hiBox * 1.0e-4);
                    try {
                        solidClass.Perform(p.Translated(n * eps), 1.0e-5);
                        if (solidClass.State() == TopAbs_IN) inwardSign = 1.0;
                        else if (solidClass.State() == TopAbs_OUT) inwardSign = -1.0;
                    } catch (...) {}
                }
            }
            if (inwardSign == 0.0) continue;

            const double dProbe = inwardSign * 1.0e-3;
            Handle(Geom_OffsetSurface) probeOff;
            try {
                probeOff = new Geom_OffsetSurface(surf, dProbe);
            } catch (...) {
                continue;
            }

            constexpr int kGrid = 12;
            GeomLProp_SLProps slProps(surf, 2, 1.0e-6);
            for (int iu = 0; iu <= kGrid; ++iu) {
                if (M3DIsThreadCancelled()) break;
                const double u = u0 + (u1 - u0) * (double(iu) / double(kGrid));
                for (int iv = 0; iv <= kGrid; ++iv) {
                    const double v = v0 + (v1 - v0) * (double(iv) / double(kGrid));
                    gp_Pnt bp, op;
                    gp_Vec bdu, bdv, odu, odv;
                    try {
                        surf->D1(u, v, bp, bdu, bdv);
                        probeOff->D1(u, v, op, odu, odv);
                        slProps.SetParameters(u, v);
                    } catch (...) {
                        continue;
                    }
                    if (!slProps.IsCurvatureDefined()) continue;
                    const gp_Vec bn = bdu.Crossed(bdv);
                    const gp_Vec on = odu.Crossed(odv);
                    const double bnMag = bn.Magnitude();
                    if (bnMag <= 1.0e-12) continue;
                    const double k1 = slProps.MinCurvature();
                    const double k2 = slProps.MaxCurvature();
                    const double detActual = on.Dot(bn) / (bnMag * bnMag);
                    const double detPlus = (1.0 + dProbe * k1) * (1.0 + dProbe * k2);
                    const double detMinus = (1.0 - dProbe * k1) * (1.0 - dProbe * k2);
                    const double s = (std::fabs(detActual - detPlus) <=
                                      std::fabs(detActual - detMinus)) ? 1.0 : -1.0;
                    double rCand = std::numeric_limits<double>::infinity();
                    for (double k : {k1, k2}) {
                        const double prod = s * inwardSign * k;
                        if (prod < -1.0e-9) {
                            const double r = -1.0 / prod;
                            if (r < rCand) rCand = r;
                        }
                    }
                    if (rCand < hiCurv) {
                        fclass.Perform(face, gp_Pnt2d(u, v), 1.0e-6);
                        if (fclass.State() == TopAbs_IN || fclass.State() == TopAbs_ON) {
                            hiCurv = rCand;
                        }
                    }
                }
            }
        }
    }
    const double result = std::min(hiBox, hiCurv);
    return (std::isfinite(result) && result > 0.0) ? result : 0.0;
}

+ (double)estimatedInwardShellCapForShape:(OCCTShape *)shape
                            atWorldPoints:(NSData *)worldPoints
                                tolerance:(double)tolerance {
    if (shape == nil || shape->_shape.IsNull()) return 0.0;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    const double *pts = count > 0 ? (const double *)worldPoints.bytes : NULL;
    M3DSignalScope _signalScope;
    try {
        OCC_CATCH_SIGNALS
        if (!M3DCachedFiniteBounds(shape)) return 0.0;
        const TopoDS_Shape &input = M3DCachedInputSolid(shape);
        TopTools_ListOfShape openFaces;
        if (count > 0) {
            const TopTools_IndexedMapOfShape &faceMap = M3DCachedFaceMap(shape);
            for (Standard_Integer i : M3DNearestFaces(faceMap, pts, count, tolerance)) {
                openFaces.Append(TopoDS::Face(faceMap(i)));
            }
            if (openFaces.IsEmpty()) return 0.0;
        }
        return M3DEstimatedInwardShellCap(shape, input, openFaces);
    } catch (Standard_Failure &) {
        return 0.0;
    } catch (...) {
        return 0.0;
    }
}

+ (double)maxInwardShellThicknessForShape:(OCCTShape *)shape
                            atWorldPoints:(NSData *)worldPoints
                                tolerance:(double)tolerance
                             sharpCorners:(BOOL)sharpCorners {
    if (shape == nil || shape->_shape.IsNull()) return 0.0;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    const double *pts = count > 0 ? (const double *)worldPoints.bytes : NULL;
    M3DSignalScope _signalScope;
    try {
        OCC_CATCH_SIGNALS
        if (!M3DCachedFiniteBounds(shape)) return 0.0;
        const TopoDS_Shape &input = M3DCachedInputSolid(shape);
        TopTools_ListOfShape openFaces;
        if (count > 0) {
            const TopTools_IndexedMapOfShape &faceMap = M3DCachedFaceMap(shape);
            for (Standard_Integer i : M3DNearestFaces(faceMap, pts, count, tolerance)) {
                openFaces.Append(TopoDS::Face(faceMap(i)));
            }
            if (openFaces.IsEmpty()) return 0.0;
        }
        const double hiBox = M3DShellOpenAxisBound(shape, openFaces);
        if (!(hiBox > 0.0)) return 0.0;
        const double est = M3DEstimatedInwardShellCap(shape, input, openFaces);
        if (M3DIsThreadCancelled()) return 0.0;

        constexpr double kBudgetSeconds = 12.0;
        const CFAbsoluteTime budgetEnd = CFAbsoluteTimeGetCurrent() + kBudgetSeconds;
        auto aborted = [&]() -> bool {
            return M3DIsThreadCancelled() || CFAbsoluteTimeGetCurrent() >= budgetEnd;
        };
        auto shellBuilds = [&](double t) -> bool {
            if (!(t > 0.0) || aborted()) return false;
            M3DSkipValidationScope skipVal;
            OCCTOpStatus *attempt = [[OCCTOpStatus alloc] init];
            OCCTShape *built = M3DShellPrepared(shape, input, openFaces, t,
                                                sharpCorners, attempt, nil);
            return built != nil;
        };

        double lo = 0.0;
        double hi = hiBox;
        if (est > 0.0 && est < hiBox * 0.99) {
            const bool estOk = shellBuilds(est);
            if (aborted()) return 0.0;
            if (estOk) {
                lo = est;
                double probe = std::min(hiBox, est * 1.15);
                bool foundUpper = false;
                while (probe < hiBox - 1.0e-6) {
                    if (aborted()) return 0.0;
                    const bool probeOk = shellBuilds(probe);
                    if (aborted()) return 0.0;
                    if (!probeOk) {
                        hi = probe;
                        foundUpper = true;
                        break;
                    }
                    lo = probe;
                    probe = std::min(hiBox, probe * 1.15);
                }
                if (!foundUpper) {
                    const bool hiBoxOk = shellBuilds(hiBox);
                    if (aborted()) return 0.0;
                    if (hiBoxOk) return hiBox;
                    hi = hiBox;
                }
            } else {
                hi = est;
            }
        } else {
            const bool hiBoxOk = shellBuilds(hiBox);
            if (aborted()) return 0.0;
            if (hiBoxOk) return hiBox;
        }

        for (int step = 0; step < 12; ++step) {
            if (aborted()) return 0.0;
            if (hi - lo <= std::max(0.15, 0.004 * hi)) break;
            const double mid = 0.5 * (lo + hi);
            const bool midOk = shellBuilds(mid);
            if (aborted()) return 0.0;
            if (midOk) lo = mid;
            else hi = mid;
        }
        if (aborted()) return 0.0;
        if (hi - lo > std::max(0.15, 0.004 * hi)) return 0.0;
        // Return the confirmed-failing upper bound `hi` (never `lo`), so the
        // caller's `thickness > cap` fast-refusal never blocks a buildable
        // thickness in `(lo, hi]` without consulting OCCT; returning 0.0 on
        // cancel/budget/non-convergence falls back to normal live OCCT checks.
        return (hi > 0.0) ? hi : 0.0;
    } catch (Standard_Failure &) {
        return 0.0;
    } catch (...) {
        return 0.0;
    }
}

// MARK: - Offset Face (spec §4.2)

// True when faces `a` and `b` meet tangentially (G1) along `edge`: their
// outward normals agree at interior samples of the edge. Geometric, not the
// edge's stored continuity flag, which only some builders (the fillet
// maker) set. A sample where either normal vanishes (a cone's apex) is
// skipped rather than counted.
static bool M3DTangentAlong(const TopoDS_Edge &edge, const TopoDS_Face &a,
                             const TopoDS_Face &b) {
    if (BRep_Tool::Degenerated(edge)) return false;
    try {
        BRepAdaptor_Curve2d ca(edge, a), cb(edge, b);
        BRepGProp_Face ga(a), gb(b);
        const double t0 = ca.FirstParameter(), t1 = ca.LastParameter();
        if (!std::isfinite(t0) || !std::isfinite(t1) || t1 - t0 <= 0) return false;
        const double cosLimit = std::cos(2.0 * M_PI / 180.0);
        int measured = 0;
        for (int k = 1; k <= 3; ++k) {
            const double t = t0 + (t1 - t0) * k / 4.0;
            const gp_Pnt2d uva = ca.Value(t), uvb = cb.Value(t);
            gp_Pnt pa, pb;
            gp_Vec na, nb;
            ga.Normal(uva.X(), uva.Y(), pa, na);
            gb.Normal(uvb.X(), uvb.Y(), pb, nb);
            if (na.Magnitude() < 1e-12 || nb.Magnitude() < 1e-12) continue;
            if (na.Normalized().Dot(nb.Normalized()) < cosLimit) return false;
            measured += 1;
        }
        return measured > 0;
    } catch (...) {
        return false;
    }
}

// The picked faces plus every face reached from them across tangent edges
// ("tangent faces are included automatically"). 1-based indices
// into `faceMap`.
static std::set<Standard_Integer> M3DTangentChain(
    const TopoDS_Shape &solid,
    const TopTools_IndexedMapOfShape &faceMap,
    const std::set<Standard_Integer> &seeds,
    const TopTools_IndexedDataMapOfShapeListOfShape *precomputedEdgeFaces = nullptr) {
    TopTools_IndexedDataMapOfShapeListOfShape localEdgeFaces;
    const TopTools_IndexedDataMapOfShapeListOfShape *edgeFacesPtr = precomputedEdgeFaces;
    if (edgeFacesPtr == nullptr) {
        TopExp::MapShapesAndAncestors(solid, TopAbs_EDGE, TopAbs_FACE, localEdgeFaces);
        edgeFacesPtr = &localEdgeFaces;
    }
    const TopTools_IndexedDataMapOfShapeListOfShape &edgeFaces = *edgeFacesPtr;
    std::set<Standard_Integer> chosen = seeds;
    std::vector<Standard_Integer> queue(seeds.begin(), seeds.end());
    while (!queue.empty()) {
        const Standard_Integer fi = queue.back();
        queue.pop_back();
        const TopoDS_Face face = TopoDS::Face(faceMap(fi));
        for (TopExp_Explorer ex(face, TopAbs_EDGE); ex.More(); ex.Next()) {
            const TopoDS_Edge edge = TopoDS::Edge(ex.Current());
            if (!edgeFaces.Contains(edge)) continue;
            const TopTools_ListOfShape &faces = edgeFaces.FindFromKey(edge);
            for (TopTools_ListIteratorOfListOfShape it(faces); it.More(); it.Next()) {
                if (it.Value().IsSame(face)) continue;
                const Standard_Integer oi = faceMap.FindIndex(it.Value());
                if (oi == 0 || chosen.count(oi) != 0) continue;
                if (!M3DTangentAlong(edge, face, TopoDS::Face(faceMap(oi)))) continue;
                chosen.insert(oi);
                queue.push_back(oi);
            }
        }
    }
    return chosen;
}

// `BRepOffsetAPI_MakeOffsetShape` with a per-face offset: the API class only
// offsets every face alike, but its `BRepOffset_MakeOffset` takes a zero
// global offset plus `SetOffsetOnFace`, which is exactly "move these faces,
// let the rest extend or trim". Subclassing keeps the API's
// Modified/Generated history for `M3DCollectMakerHistory`.
class M3DFaceOffsetMaker : public BRepOffsetAPI_MakeOffsetShape {
public:
    /// `complete`: intersect every pair of offset faces, not only adjacent
    /// ones (BRepOffset's "Intersection" flag) — what a corner where three
    /// moved-or-extended faces meet (a chamfered box) needs.
    void PerformOnFaces(const TopoDS_Shape &shape, const TopTools_ListOfShape &faces,
                        double offset, double tolerance, GeomAbs_JoinType join,
                        bool complete, const Message_ProgressRange &range) {
        NotDone();
        myLastUsedAlgo = OffsetAlgo_JOIN;
        myOffsetShape.Initialize(shape, 0.0, tolerance, BRepOffset_Skin,
                                 complete ? Standard_True : Standard_False,
                                 Standard_False, join, Standard_False, Standard_False);
        for (TopTools_ListIteratorOfListOfShape it(faces); it.More(); it.Next()) {
            myOffsetShape.SetOffsetOnFace(TopoDS::Face(it.Value()), offset);
        }
        myOffsetShape.MakeOffsetShape(range);
        if (!myOffsetShape.IsDone()) return;
        myShape = myOffsetShape.Shape();
        Done();
    }
    int ErrorCode() const { return (int)myOffsetShape.Error(); }
};

// A flat face pushed IN past where BRepOffset can follow — a chamfer cutting
// on into the round beside it, which takes faces away (the
// round is eaten). Valid when the face is OUTERMOST along its normal (no
// vertex of the solid beyond its plane: a chamfer, a top): then the offset
// removes exactly the material beyond the moved plane that is joined to the
// face, which a cut makes. Null when the face is not flat or not outermost,
// or the cut fails. `cut` keeps the maker alive for the caller's history.
// A flat face pushed IN by |d| can only take away material inside the slab
// between its plane and the plane |d| behind it (a tangent round that rides
// along only removes material within |d| of itself). So the body's vertex
// deepest behind the face — farther than |d| from the plane and from every
// moving face — must still be on the result. OCCT's offset sometimes builds
// a valid solid out of the wrong piece instead: a wall pushed past four
// holes came back as the 1.5 mm³ block between them, not the 22 mm³ part
// (2026-12-04, "the face disappears when it touches the holes"). Returns
// false when there is no such vertex (nothing to check against).
static bool M3DPushWitness(const TopoDS_Shape &input, const TopoDS_Face &face,
                            const TopTools_ListOfShape &moving, double distance,
                            double tolerance, TopoDS_Vertex &witness, double &margin) {
    if (!(distance < 0) || face.IsNull()) return false;
    try {
        BRepAdaptor_Surface surface(face);
        if (surface.GetType() != GeomAbs_Plane) return false;
        double u0, u1, v0, v1;
        BRepTools::UVBounds(face, u0, u1, v0, v1);
        gp_Pnt origin;
        gp_Vec outward;
        BRepGProp_Face(face).Normal((u0 + u1) / 2, (v0 + v1) / 2, origin, outward);
        if (outward.Magnitude() < 1e-12) return false;
        const gp_Vec n = gp_Vec(gp_Dir(outward));
        Bnd_Box box;
        BRepBndLib::Add(input, box);
        if (box.IsVoid()) return false;
        // The body's own precision, not the pick tolerance (a loose
        // match distance, 0.4 mm on a 4 mm part).
        (void)tolerance;
        margin = std::max({M3DMaxTolerance(input) * 10, sqrt(box.SquareExtent()) * 1e-5, 1e-5});
        TopTools_IndexedMapOfShape vertices;
        TopExp::MapShapes(input, TopAbs_VERTEX, vertices);
        double deepest = fabs(distance) + margin;
        bool found = false;
        for (Standard_Integer i = 1; i <= vertices.Extent(); ++i) {
            const TopoDS_Vertex v = TopoDS::Vertex(vertices(i));
            const double depth = -gp_Vec(origin, BRep_Tool::Pnt(v)).Dot(n);
            if (depth <= deepest) continue;
            bool clear = true;
            for (TopTools_ListIteratorOfListOfShape it(moving); it.More() && clear; it.Next()) {
                BRepExtrema_DistShapeShape dist(v, it.Value());
                clear = dist.IsDone() && dist.Value() > fabs(distance) + margin;
            }
            if (!clear) continue;
            deepest = depth;
            witness = v;
            found = true;
        }
        return found;
    } catch (...) {
        return false;
    }
}

// The witness of `M3DPushWitness` still lies on `result`.
static bool M3DKeepsWitness(const TopoDS_Shape &result, const TopoDS_Vertex &witness,
                             double margin) {
    try {
        BRepExtrema_DistShapeShape dist(witness, result);
        return dist.IsDone() && dist.Value() <= margin;
    } catch (...) {
        return false;
    }
}

static TopoDS_Shape M3DPlanarPushByCut(const TopoDS_Shape &input, const TopoDS_Face &face,
                                        double distance, double tolerance,
                                        std::unique_ptr<BRepAlgoAPI_Cut> &cut) {
    if (!(distance < 0)) return TopoDS_Shape();
    try {
        BRepAdaptor_Surface surface(face);
        if (surface.GetType() != GeomAbs_Plane) return TopoDS_Shape();
        // The OUTWARD normal from the face itself: the plane's own axis can
        // point either way (an indirect frame, a reversed face).
        double u0, u1, v0, v1;
        BRepTools::UVBounds(face, u0, u1, v0, v1);
        gp_Pnt origin;
        gp_Vec outward;
        BRepGProp_Face(face).Normal((u0 + u1) / 2, (v0 + v1) / 2, origin, outward);
        if (outward.Magnitude() < 1e-12) return TopoDS_Shape();
        const gp_Dir n(outward);
        Bnd_Box box;
        BRepBndLib::Add(input, box);
        if (box.IsVoid()) return TopoDS_Shape();
        const double size = sqrt(box.SquareExtent());
        const double slack = std::max(1e-6, size * 1e-7) + tolerance * 1e-3;
        // Outermost: nothing of the solid lies beyond the face's plane.
        TopTools_IndexedMapOfShape vertices;
        TopExp::MapShapes(input, TopAbs_VERTEX, vertices);
        for (Standard_Integer i = 1; i <= vertices.Extent(); ++i) {
            const gp_Pnt p = BRep_Tool::Pnt(TopoDS::Vertex(vertices(i)));
            if (gp_Vec(origin, p).Dot(gp_Vec(n)) > slack) return TopoDS_Shape();
        }
        // A slab from the moved plane outward, wide enough for the whole body.
        const double span = size * 4 + fabs(distance) * 2 + 1;
        const gp_Pnt moved = origin.Translated(gp_Vec(n) * distance);
        const gp_Ax3 frame(moved, n);
        const gp_Dir xd = frame.XDirection(), yd = frame.YDirection();
        const gp_Pnt corner = moved.Translated(gp_Vec(xd) * (-span / 2) + gp_Vec(yd) * (-span / 2));
        const TopoDS_Shape slab = BRepPrimAPI_MakeBox(gp_Ax2(corner, n, xd), span, span, span).Shape();
        // Only the material joined to the face goes: a separate piece of the
        // body beyond the plane is not the face's to take.
        BRepAlgoAPI_Common common;
        M3DBuildBoolean(common, input, slab);
        if (!common.IsDone() || common.HasErrors()) return TopoDS_Shape();
        TopoDS_Compound taken;
        BRep_Builder builder;
        builder.MakeCompound(taken);
        int pieces = 0, kept = 0;
        for (TopExp_Explorer ex(common.Shape(), TopAbs_SOLID); ex.More(); ex.Next()) {
            pieces += 1;
            BRepExtrema_DistShapeShape dist(ex.Current(), face);
            if (dist.IsDone() && dist.Value() <= std::max(tolerance, slack)) {
                builder.Add(taken, ex.Current());
                kept += 1;
            }
        }
        if (kept == 0) return TopoDS_Shape();
        TopTools_ListOfShape args, tools;
        args.Append(input);
        tools.Append(kept == pieces ? slab : TopoDS_Shape(taken));
        cut = std::make_unique<BRepAlgoAPI_Cut>();
        cut->SetArguments(args);
        cut->SetTools(tools);
        cut->SetNonDestructive(Standard_True);
        M3DConfigureBoolean(*cut);
        M3DDeadlineProgress *deadline = new M3DDeadlineProgress(kM3DOpDeadlineSeconds);
        Handle(Message_ProgressIndicator) progress(deadline);
        cut->Build(progress->Start());
        if (deadline->Fired()) return TopoDS_Shape();
        if (!cut->IsDone() || cut->HasErrors()) return TopoDS_Shape();
        return cut->Shape();
    } catch (...) {
        return TopoDS_Shape();
    }
}

// Fast local Push/Pull for a planar face whose neighbours are all planar and
// perpendicular: builds only the prism delta against the local sliding faces
// instead of running global BRepOffset over the whole solid.
// `BRepFeat_MakePrism` runs `BRepFeat_Builder` (`BOPAlgo_BOP`) without
// `SetNonDestructive(Standard_True)`, so `M3DLocalPrismPush` runs on an
// isolated `BRepTools_Modifier` copy using `M3DShareMeshCopyModification`
// (sharing underlying geometry and existing face triangulations by handle so
// `input` is never mutated even if a candidate is rejected).
static bool M3DCollectLocalPrismSlidingEdges(
    const TopoDS_Shape &input,
    const TopoDS_Face &face,
    gp_Dir &outNormal,
    double &outFaceArea,
    std::vector<std::pair<TopoDS_Edge, TopoDS_Face>> &outSlidingEdges) {
    if (face.IsNull()) return false;
    try {
        BRepAdaptor_Surface surf(face, Standard_False);
        if (surf.GetType() != GeomAbs_Plane) return false;

        double u0, u1, v0, v1;
        BRepTools::UVBounds(face, u0, u1, v0, v1);
        gp_Pnt origin;
        gp_Vec outward;
        BRepGProp_Face(face).Normal((u0 + u1) / 2, (v0 + v1) / 2, origin, outward);
        if (outward.Magnitude() < 1e-12) return false;
        outNormal = gp_Dir(outward);

        GProp_GProps props;
        BRepGProp::SurfaceProperties(face, props);
        const double area = props.Mass();
        if (!(area > 1e-12) || !std::isfinite(area)) return false;
        outFaceArea = area;

        TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;
        TopExp::MapShapesAndAncestors(input, TopAbs_EDGE, TopAbs_FACE, edgeFaces);
        TopTools_IndexedMapOfShape seenEdges;
        outSlidingEdges.clear();

        for (TopExp_Explorer ex(face, TopAbs_EDGE); ex.More(); ex.Next()) {
            const TopoDS_Edge &edge = TopoDS::Edge(ex.Current());
            if (!seenEdges.Add(edge)) continue;
            if (BRep_Tool::Degenerated(edge)) return false;
            if (!edgeFaces.Contains(edge)) return false;

            std::vector<TopoDS_Face> distinctOthers;
            for (TopTools_ListIteratorOfListOfShape it(edgeFaces.FindFromKey(edge)); it.More(); it.Next()) {
                const TopoDS_Face candidate = TopoDS::Face(it.Value());
                if (candidate.IsSame(face)) continue;
                bool seen = false;
                for (const TopoDS_Face &prev : distinctOthers) {
                    if (candidate.IsSame(prev)) { seen = true; break; }
                }
                if (!seen) distinctOthers.push_back(candidate);
            }
            if (distinctOthers.size() != 1) return false;

            const TopoDS_Face &otherFace = distinctOthers[0];
            BRepAdaptor_Surface otherSurf(otherFace, Standard_False);
            if (otherSurf.GetType() != GeomAbs_Plane) return false;
            const gp_Dir otherN = otherSurf.Plane().Axis().Direction();
            if (fabs(gp_Vec(outNormal).Dot(gp_Vec(otherN))) > 1e-4) return false;

            outSlidingEdges.emplace_back(edge, otherFace);
        }
        return !outSlidingEdges.empty();
    } catch (...) {
        return false;
    }
}

static bool M3DLocalPrismPush(const TopoDS_Shape &input,
                               const TopoDS_Face &face,
                               double distance,
                               std::unique_ptr<BRepFeat_MakePrism> &outPrism,
                               std::unique_ptr<BRepTools_Modifier> &outCopy,
                               double &outFaceArea) {
    if (face.IsNull() || !std::isfinite(distance) || fabs(distance) < 1e-7) return false;
    try {
        gp_Dir n;
        std::vector<std::pair<TopoDS_Edge, TopoDS_Face>> slidingEdges;
        if (!M3DCollectLocalPrismSlidingEdges(input, face, n, outFaceArea, slidingEdges)) {
            return false;
        }

        auto copier = std::make_unique<BRepTools_Modifier>(input, new M3DShareMeshCopyModification());
        if (!copier->IsDone()) return false;
        const TopoDS_Shape copiedInput = copier->ModifiedShape(input);
        if (copiedInput.IsNull()) return false;
        const TopoDS_Shape mappedFaceShape = copier->ModifiedShape(face);
        if (mappedFaceShape.IsNull() || mappedFaceShape.ShapeType() != TopAbs_FACE) return false;
        const TopoDS_Face copiedFace = TopoDS::Face(mappedFaceShape);

        const gp_Dir dir = distance > 0 ? n : n.Reversed();
        const Standard_Integer fuse = distance > 0 ? 1 : 0;
        auto prism = std::make_unique<BRepFeat_MakePrism>();
        prism->Init(copiedInput, copiedFace, copiedFace, dir, fuse, /*Modify=*/Standard_False);
        for (const auto &pair : slidingEdges) {
            const TopoDS_Shape mappedEdge = copier->ModifiedShape(pair.first);
            const TopoDS_Shape mappedOther = copier->ModifiedShape(pair.second);
            if (mappedEdge.IsNull() || mappedEdge.ShapeType() != TopAbs_EDGE
                || mappedOther.IsNull() || mappedOther.ShapeType() != TopAbs_FACE) {
                return false;
            }
            prism->Add(TopoDS::Edge(mappedEdge), TopoDS::Face(mappedOther));
        }
        prism->Perform(fabs(distance));
        if (!prism->IsDone() || prism->Shape().IsNull()) return false;
        outPrism = std::move(prism);
        outCopy = std::move(copier);
        return true;
    } catch (...) {
        return false;
    }
}

static const char *M3DOffsetErrorName(int code) {
    static const char *const names[] = {
        "NoError", "UnknownError", "BadNormalsOnGeometry", "C0Geometry",
        "NullOffset", "NotConnectedShell", "CannotTrimEdges",
        "CannotFuseVertices", "CannotExtentEdge", "UserBreak", "MixedConnectivity"};
    return (code >= 0 && code < 11) ? names[code] : "?";
}

// MARK: - Blend radius (Offset Face's Radius / Diameter on a fillet)

// The blend radius of `face` in `solid`, or 0 when it is not a blend: a
// torus (a fillet on a curved edge), or a cylinder tangent to neighbours
// along at least two STRAIGHT edges (a fillet on a straight edge; a hole's
// wall is tangent to rounded rims only along circles). Either way it must
// touch at least two faces tangentially. `supports`, when given, receives
// those tangent neighbours.
static double M3DBlendRadius(const TopoDS_Face &face,
                              const TopTools_IndexedDataMapOfShapeListOfShape &edgeFaces,
                              std::vector<TopoDS_Face> *supports = nullptr) {
    double radius = 0;
    bool isTorus = false;
    try {
        BRepAdaptor_Surface surface(face);
        if (surface.GetType() == GeomAbs_Cylinder) {
            radius = surface.Cylinder().Radius();
        } else if (surface.GetType() == GeomAbs_Torus) {
            radius = surface.Torus().MinorRadius();
            isTorus = true;
        } else {
            return 0;
        }
    } catch (...) {
        return 0;
    }
    std::vector<TopoDS_Face> found;
    int straightTangents = 0;
    for (TopExp_Explorer ex(face, TopAbs_EDGE); ex.More(); ex.Next()) {
        const TopoDS_Edge edge = TopoDS::Edge(ex.Current());
        if (!edgeFaces.Contains(edge)) continue;
        for (TopTools_ListIteratorOfListOfShape it(edgeFaces.FindFromKey(edge)); it.More(); it.Next()) {
            if (it.Value().IsSame(face)) continue;
            const TopoDS_Face other = TopoDS::Face(it.Value());
            if (!M3DTangentAlong(edge, face, other)) continue;
            try {
                if (BRepAdaptor_Curve(edge).GetType() == GeomAbs_Line) straightTangents += 1;
            } catch (...) {}
            bool seen = false;
            for (const TopoDS_Face &f : found) seen = seen || f.IsSame(other);
            if (!seen) found.push_back(other);
        }
    }
    if (found.size() < 2) return 0;
    if (!isTorus && straightTangents < 2) return 0;
    if (supports != nullptr) *supports = found;
    return radius;
}

// +1 when the blend face's outward normal points away from its cylinder's
// axis (a convex round: an outward offset grows it), -1 when toward it (a
// concave fillet: an outward offset shrinks it), 0 when not a cylinder.
static int M3DBlendConvexity(const TopoDS_Face &face) {
    try {
        BRepAdaptor_Surface surface(face);
        if (surface.GetType() != GeomAbs_Cylinder) return 0;
        const gp_Ax1 axis = surface.Cylinder().Axis();
        BRepGProp_Face props(face);
        double u0, u1, v0, v1;
        props.Bounds(u0, u1, v0, v1);
        gp_Pnt p;
        gp_Vec n;
        props.Normal((u0 + u1) / 2, (v0 + v1) / 2, p, n);
        const gp_Vec along(axis.Direction());
        gp_Vec radial(axis.Location(), p);
        radial -= along * radial.Dot(along);
        if (n.Magnitude() < 1e-12 || radial.Magnitude() < 1e-12) return 0;
        return n.Dot(radial) > 0 ? 1 : -1;
    } catch (...) {
        return 0;
    }
}

// The outward unit normal of `face` at the point of it nearest `p`; a zero
// vector when it can't be evaluated.
static gp_Vec M3DFaceNormalNear(const TopoDS_Face &face, const gp_Pnt &p) {
    try {
        Handle(Geom_Surface) surface = BRep_Tool::Surface(face);
        GeomAPI_ProjectPointOnSurf project(p, surface);
        if (project.NbPoints() == 0) return gp_Vec();
        double u, v;
        project.LowerDistanceParameters(u, v);
        BRepGProp_Face props(face);
        gp_Pnt at;
        gp_Vec n;
        props.Normal(u, v, at, n);
        return n.Magnitude() > 1e-12 ? n.Normalized() : gp_Vec();
    } catch (...) {
        return gp_Vec();
    }
}

static gp_Pnt M3DEdgeMidpoint(const TopoDS_Edge &edge) {
    BRepAdaptor_Curve curve(edge);
    return curve.Value((curve.FirstParameter() + curve.LastParameter()) / 2);
}

// Whether a round re-made at `newRadius` is gone (its faces meet sharp).
// One test for both the decision to take the sharp path and the re-round,
// so a radius between two thresholds can't be attempted as a sliver fillet.
static bool M3DRoundIsGone(double newRadius, double tolerance) {
    return newRadius <= std::max(tolerance, 1e-3);
}

// The material a concentric round of radius `newRadius` about `axis` takes
// off a sharp convex edge (or, `convexity` −1, fills into a concave one):
// the prism between the axis, its two tangent points and the corner where
// the two moved planes meet, minus the cylinder. The planes are the round's
// supports moved by the offset: outward normals `nA`, `nB`, each now
// `newRadius` from the axis. `t0`…`t1` is the round's extent along the axis.
// Unlike a fillet it needs no edge and no faces of a given size: when the
// grown round reaches past a support (a bevel used up), the cylinder simply
// runs on into whatever face it meets. Null when
// the planes are parallel.
static TopoDS_Shape M3DConcentricRoundWedge(const gp_Ax1 &axis, double newRadius,
                                             int convexity, gp_Vec nA, gp_Vec nB,
                                             double t0, double t1) {
    const gp_Vec D(axis.Direction());
    nA -= D * nA.Dot(D);
    nB -= D * nB.Dot(D);
    if (nA.Magnitude() < 1e-9 || nB.Magnitude() < 1e-9) return TopoDS_Shape();
    nA.Normalize();
    nB.Normalize();
    // The corner x (from the axis): x·nA = x·nB = ±R', x·D = 0.
    const gp_Vec bxd = nB.Crossed(D), dxa = D.Crossed(nA);
    const double det = nA.Dot(bxd);
    if (fabs(det) < 1e-6) return TopoDS_Shape();
    const double s = convexity * newRadius;
    const gp_Vec corner = (bxd * s + dxa * s) / det;
    const double margin = std::max(1.0, 0.1 * newRadius);
    const double length = (t1 - t0) + 2 * margin;
    const gp_Pnt base = axis.Location().Translated(D * (t0 - margin));
    BRepBuilderAPI_MakePolygon polygon;
    polygon.Add(base);
    polygon.Add(base.Translated(nA * s));
    polygon.Add(base.Translated(corner));
    polygon.Add(base.Translated(nB * s));
    polygon.Close();
    if (!polygon.IsDone()) return TopoDS_Shape();
    BRepBuilderAPI_MakeFace profile(polygon.Wire(), Standard_True);
    if (!profile.IsDone()) return TopoDS_Shape();
    BRepPrimAPI_MakePrism prism(profile.Face(), D * length);
    if (!prism.IsDone()) return TopoDS_Shape();
    // The cylinder overruns the prism's ends: no coplanar caps in the cut.
    BRepPrimAPI_MakeCylinder cylinder(
        gp_Ax2(base.Translated(D * -1.0), gp_Dir(D)), newRadius, length + 2.0);
    BRepAlgoAPI_Cut wedge;
    M3DBuildBoolean(wedge, prism.Shape(), cylinder.Shape());
    if (!wedge.IsDone() || wedge.HasErrors()) return TopoDS_Shape();
    return wedge.Shape();
}

// What M3DConcentricRoundWedge needs to re-make a cylindrical round with
// two flat supports: its axis, its extent along it, and the supports'
// outward normals. False for any other round. (Struct M3DRoundGeometry is
// declared earlier for OCCTReblendPlan.)
static bool M3DRoundGeometryOf(const TopoDS_Face &face,
                                const std::vector<TopoDS_Face> &supports,
                                M3DRoundGeometry &out) {
    try {
        if (supports.size() != 2
            || BRepAdaptor_Surface(face).GetType() != GeomAbs_Cylinder
            || BRepAdaptor_Surface(supports[0]).GetType() != GeomAbs_Plane
            || BRepAdaptor_Surface(supports[1]).GetType() != GeomAbs_Plane) return false;
        out.axis = BRepAdaptor_Surface(face).Cylinder().Axis();
        const gp_Pnt o = out.axis.Location();
        const gp_Vec along(out.axis.Direction());
        Bnd_Box box;
        BRepBndLib::Add(face, box);
        double x0, y0, z0, x1, y1, z1;
        box.Get(x0, y0, z0, x1, y1, z1);
        double lo = 1e300, hi = -1e300;
        for (int c = 0; c < 8; ++c) {
            const gp_Pnt p((c & 1) ? x1 : x0, (c & 2) ? y1 : y0, (c & 4) ? z1 : z0);
            const double t = gp_Vec(o, p).Dot(along);
            lo = std::min(lo, t);
            hi = std::max(hi, t);
        }
        out.t0 = lo;
        out.t1 = hi;
        out.nA = M3DFaceNormalNear(supports[0], o);
        out.nB = M3DFaceNormalNear(supports[1], o);
        return out.nA.Magnitude() > 0.5 && out.nB.Magnitude() > 0.5 && hi > lo;
    } catch (...) {
        return false;
    }
}

// Shifts a cylindrical round's axis so it sits `newRadius` from both flat
// supports: v·nA = v·nB = convexity * (oldRadius − newRadius), v·D = 0.
static bool M3DShiftedRoundAxis(const M3DRoundGeometry &g,
                                 double oldRadius,
                                 double newRadius,
                                 int convexity,
                                 gp_Ax1 &outAxis) {
    const gp_Vec D(g.axis.Direction());
    gp_Vec nA = g.nA - D * g.nA.Dot(D), nB = g.nB - D * g.nB.Dot(D);
    if (nA.Magnitude() < 1e-9 || nB.Magnitude() < 1e-9) return false;
    nA.Normalize();
    nB.Normalize();
    const gp_Vec bxd = nB.Crossed(D), dxa = D.Crossed(nA);
    const double det = nA.Dot(bxd);
    if (fabs(det) < 1e-6) return false;
    const double shift = convexity * (oldRadius - newRadius);
    const gp_Vec v = (bxd * shift + dxa * shift) / det;
    outAxis = gp_Ax1(g.axis.Location().Translated(v), g.axis.Direction());
    return true;
}

struct M3DExpectedCylinderRound {
    TopoDS_Edge edge;
    gp_Ax1 axis;
    double radius;
};

// Returns true iff every face generated by `fillet` for each expected
// cylindrical round between two flat supports is still a cylinder of the
// expected radius and collinear with the expected axis (rejecting MitCAD
// rolling-ball overflow onto a third face such as the top face past a bevel).
static bool M3DFilletMatchesExpectedCylinders(
    BRepFilletAPI_MakeFillet &fillet,
    const std::vector<M3DExpectedCylinderRound> &expected) {
    if (expected.empty()) return true;
    bool sawAnyGenerated = false;
    for (const auto &entry : expected) {
        const TopTools_ListOfShape &gen = fillet.Generated(entry.edge);
        if (gen.IsEmpty()) {
            if (expected.size() == 1) return false;
            continue;
        }
        sawAnyGenerated = true;
        for (TopTools_ListIteratorOfListOfShape it(gen); it.More(); it.Next()) {
            if (it.Value().ShapeType() != TopAbs_FACE) return false;
            BRepAdaptor_Surface surf(TopoDS::Face(it.Value()), Standard_False);
            if (surf.GetType() != GeomAbs_Cylinder) return false;
            const gp_Cylinder cyl = surf.Cylinder();
            auto matches = [&](const M3DExpectedCylinderRound &target) -> bool {
                const double tol = 1e-3 * std::max(1.0, target.radius);
                if (fabs(cyl.Radius() - target.radius) > tol) return false;
                if (fabs(gp_Vec(cyl.Axis().Direction()).Dot(gp_Vec(target.axis.Direction())))
                    < 1.0 - 1e-4) {
                    return false;
                }
                const gp_Lin axisLine(target.axis);
                return axisLine.Distance(cyl.Axis().Location()) <= tol;
            };
            if (expected.size() == 1) {
                if (!matches(entry)) return false;
            } else {
                bool matchedAny = false;
                for (const auto &candidate : expected) {
                    if (matches(candidate)) {
                        matchedAny = true;
                        break;
                    }
                }
                if (!matchedAny) return false;
            }
        }
    }
    return sawAnyGenerated;
}

// Offset Face on a tangent chain that runs through rounds, the way
// it should: the rounds are concentric offsets of themselves, so a convex
// round of radius r becomes r + d (a concave one r − d) — and once that
// reaches zero the round is gone and its two faces meet in a sharp edge.
// BRepOffset can't take a round through zero (it hands back a sliver), so:
// take the rounds off (the faces they join extend back to sharp edges),
// offset the chain's other faces by `distance`, and round the sharp edges
// again at their new radius, or leave them sharp. Only cylindrical rounds;
// null with `why` when a step fails.
static TopoDS_Shape M3DOffsetChainThroughSharp(
    const TopoDS_Shape &input,
    const TopTools_IndexedMapOfShape &faceMap,
    const std::set<Standard_Integer> &chain,
    double distance, double tolerance,
    double endTime, NSString *__autoreleasing *why,
    const TopTools_IndexedDataMapOfShapeListOfShape *precomputedEdgeFaces = nullptr) {
    auto fail = [&](NSString *reason) {
        if (why != nullptr) *why = reason;
        return TopoDS_Shape();
    };
    TopTools_IndexedDataMapOfShapeListOfShape localEdgeFaces;
    const TopTools_IndexedDataMapOfShapeListOfShape *edgeFacesPtr = precomputedEdgeFaces;
    if (edgeFacesPtr == nullptr) {
        TopExp::MapShapesAndAncestors(input, TopAbs_EDGE, TopAbs_FACE, localEdgeFaces);
        edgeFacesPtr = &localEdgeFaces;
    }
    const TopTools_IndexedDataMapOfShapeListOfShape &edgeFaces = *edgeFacesPtr;
    // Each round with the faces it joins (its tangent neighbours): a restored
    // edge belongs to the round whose two faces it now joins.
    // `wedgeable`: two flat supports, so M3DConcentricRoundWedge can re-make
    // it when a fillet can't (axis, extent along it, the supports' normals).
    struct Blend {
        Standard_Integer index; double radius; int convexity;
        std::vector<TopoDS_Face> supports;
        bool wedgeable = false;
        gp_Ax1 axis; double t0 = 0, t1 = 0; gp_Vec nA, nB;
    };
    std::vector<Blend> blends;
    for (Standard_Integer i : chain) {
        const TopoDS_Face face = TopoDS::Face(faceMap(i));
        std::vector<TopoDS_Face> supports;
        const double r = M3DBlendRadius(face, edgeFaces, &supports);
        if (r <= 0) continue;
        const int convexity = M3DBlendConvexity(face);
        if (convexity == 0) return fail(@"only cylindrical rounds can be offset through");
        Blend blend{i, r, convexity, supports};
        M3DRoundGeometry geometry;
        if (M3DRoundGeometryOf(face, supports, geometry)) {
            blend.wedgeable = true;
            blend.axis = geometry.axis;
            blend.t0 = geometry.t0;
            blend.t1 = geometry.t1;
            blend.nA = geometry.nA;
            blend.nB = geometry.nB;
        }
        blends.push_back(blend);
    }
    if (blends.empty()) return fail(@"no round in the chain");

    TopTools_ListOfShape toRemove;
    for (const Blend &b : blends) toRemove.Append(faceMap(b.index));
    BRepAlgoAPI_Defeaturing defeat;
    defeat.SetShape(input);
    defeat.AddFacesToRemove(toRemove);
    {
        M3DDeadlineProgress *deadline =
            new M3DDeadlineProgress(std::max(0.0, endTime - CFAbsoluteTimeGetCurrent()));
        Handle(Message_ProgressIndicator) progress(deadline);
        defeat.Build(progress->Start());
        if (deadline->Fired()) return fail(@"it took too long (the offset exceeded the kernel deadline)");
    }
    if (!defeat.IsDone() || defeat.HasErrors()) return fail(@"the rounds could not be taken off");
    const TopoDS_Shape sharp = defeat.Shape();

    // The chain's other faces, as they are in the sharp solid.
    auto imagesOf = [&](const TopoDS_Shape &face) {
        TopTools_ListOfShape list;
        try {
            const TopTools_ListOfShape &modified = defeat.Modified(face);
            if (!modified.IsEmpty()) list = modified;
            else if (!defeat.IsDeleted(face)) list.Append(face);
        } catch (...) {
            list.Append(face);
        }
        return list;
    };
    TopTools_ListOfShape moved;
    TopTools_IndexedMapOfShape movedMap;
    for (Standard_Integer i : chain) {
        bool isBlend = false;
        for (const Blend &b : blends) isBlend = isBlend || b.index == i;
        if (isBlend) continue;
        TopTools_ListOfShape images = imagesOf(faceMap(i));
        for (TopTools_ListIteratorOfListOfShape it(images); it.More(); it.Next()) {
            if (movedMap.Add(it.Value())) moved.Append(it.Value());
        }
    }
    if (moved.IsEmpty()) return fail(@"the round has no faces to move with it");

    // The restored sharp edges: new in the sharp solid, joining the images of
    // two faces one round joined (adjacency, not distance: two rounds of
    // different radii side by side must each keep their own). Each keeps its
    // round's radius and which way it bends. Every round must get one.
    struct Restored { TopoDS_Edge edge; TopoDS_Face a, b; double radius; int convexity; size_t blend; };
    std::vector<Restored> restored;
    std::vector<std::vector<TopTools_ListOfShape>> supportImages(blends.size());
    for (size_t k = 0; k < blends.size(); ++k) {
        for (const TopoDS_Face &f : blends[k].supports) supportImages[k].push_back(imagesOf(f));
    }
    auto supportIndex = [&](size_t k, const TopoDS_Shape &face) -> int {
        for (size_t j = 0; j < supportImages[k].size(); ++j) {
            for (TopTools_ListIteratorOfListOfShape it(supportImages[k][j]); it.More(); it.Next()) {
                if (it.Value().IsSame(face)) return (int)j;
            }
        }
        return -1;
    };
    TopTools_IndexedMapOfShape oldEdges;
    TopExp::MapShapes(input, TopAbs_EDGE, oldEdges);
    TopTools_IndexedDataMapOfShapeListOfShape sharpEdgeFaces;
    TopExp::MapShapesAndAncestors(sharp, TopAbs_EDGE, TopAbs_FACE, sharpEdgeFaces);
    std::vector<bool> blendRestored(blends.size(), false);
    for (Standard_Integer i = 1; i <= sharpEdgeFaces.Extent(); ++i) {
        const TopoDS_Edge edge = TopoDS::Edge(sharpEdgeFaces.FindKey(i));
        if (oldEdges.Contains(edge) || BRep_Tool::Degenerated(edge)) continue;
        const TopTools_ListOfShape &faces = sharpEdgeFaces(i);
        if (faces.Extent() != 2) continue;
        // The rounds whose two faces this edge joins; when several do (two
        // rounds between the same faces), the one the edge lies under.
        long owner = -1;
        double best = 1e300;
        for (size_t k = 0; k < blends.size(); ++k) {
            const int a = supportIndex(k, faces.First()), b = supportIndex(k, faces.Last());
            if (a < 0 || b < 0 || a == b) continue;
            double d = 0, reach = blends[k].radius;
            try {
                BRepAdaptor_Curve curve(edge);
                const gp_Pnt mid = curve.Value((curve.FirstParameter() + curve.LastParameter()) / 2);
                BRepExtrema_DistShapeShape dist(BRepBuilderAPI_MakeVertex(mid).Shape(),
                                                faceMap(blends[k].index));
                d = dist.IsDone() ? dist.Value() : 1e299;
                // A round turning through θ leaves its restored edge
                // r (1/cos(θ/2) − 1) from it: 0.41 r at 90°, past r above
                // ~106° (an acute wedge). Allow that, with r as the floor;
                // well beyond it is some other edge between the same faces.
                const gp_Vec na = M3DFaceNormalNear(TopoDS::Face(faces.First()), mid);
                const gp_Vec nb = M3DFaceNormalNear(TopoDS::Face(faces.Last()), mid);
                const double halfCos = sqrt(std::max(0.0, (1 + na.Dot(nb)) / 2));
                if (na.Magnitude() > 0.5 && nb.Magnitude() > 0.5) {
                    reach = std::max(reach, blends[k].radius
                                     * (1 / std::max(halfCos, 0.05) - 1));
                }
            } catch (...) {
                d = 1e299;
            }
            if (d > reach + tolerance) continue;
            if (d < best) { best = d; owner = (long)k; }
        }
        if (owner < 0) continue;
        const Blend &b = blends[(size_t)owner];
        restored.push_back({edge, TopoDS::Face(faces.First()), TopoDS::Face(faces.Last()),
                            b.radius, b.convexity, (size_t)owner});
        blendRestored[(size_t)owner] = true;
    }
    for (bool found : blendRestored) {
        if (!found) return fail(@"the edge under the round could not be found");
    }

    // Move the chain's faces; their neighbours extend or trim to meet them.
    // Validate each candidate before accepting it: OCCT can report IsDone() on
    // an inside-out or inverted-holes solid (e.g. -3.588 on a holed block).
    const double sharpBefore = M3DVolume(sharp);
    auto extractValidOffset = [&](const TopoDS_Shape &built,
                                  TopoDS_Shape &outCandidate,
                                  TopoDS_Shape &outChecked) -> bool {
        int solidCount = 0;
        TopoDS_Shape candidate = M3DExtractSingleSolid(built, solidCount);
        if (candidate.IsNull()) {
            TopExp_Explorer shells(built, TopAbs_SHELL);
            if (shells.More()) {
                BRepBuilderAPI_MakeSolid mkSolid(TopoDS::Shell(shells.Current()));
                if (mkSolid.IsDone()) candidate = mkSolid.Solid();
            }
        }
        if (candidate.IsNull()) return false;
        const TopoDS_Shape checked = M3DHealAndValidate(candidate);
        if (checked.IsNull()) return false;
        const double after = M3DVolume(checked);
        if (!(after > 0)) return false;
        if (sharpBefore > 0) {
            const bool unchanged = fabs(after - sharpBefore) <= sharpBefore * 1e-9;
            const bool wrongWay = distance > 0 ? (after < sharpBefore) : (after > sharpBefore);
            if (unchanged || wrongWay) return false;
        }
        outCandidate = candidate;
        outChecked = checked;
        return true;
    };
    M3DFaceOffsetMaker makers[3];
    M3DFaceOffsetMaker *made = nullptr;
    TopoDS_Shape offset;
    for (int k = 0; k < 3 && made == nullptr; ++k) {
        const double remaining = endTime - CFAbsoluteTimeGetCurrent();
        if (remaining <= 0) return fail(@"it took too long (the offset exceeded the kernel deadline)");
        M3DDeadlineProgress *deadline = new M3DDeadlineProgress(remaining);
        Handle(Message_ProgressIndicator) progress(deadline);
        const GeomAbs_JoinType join = (k < 2) ? GeomAbs_Intersection : GeomAbs_Arc;
        const bool complete = (k == 0);
        try {
            makers[k].PerformOnFaces(sharp, moved, distance, 1.0e-3, join,
                                     complete, progress->Start());
        } catch (...) {
            continue;
        }
        if (deadline->Fired()) return fail(@"it took too long (the offset exceeded the kernel deadline)");
        if (!makers[k].IsDone() || makers[k].Shape().IsNull()) continue;
        TopoDS_Shape candidate, checked;
        if (!extractValidOffset(makers[k].Shape(), candidate, checked)) continue;
        made = &makers[k];
        offset = candidate;
    }
    // When an intermediate planar face (such as a bevel) vanishes during an
    // outward move on a holed body, `complete = false` cannot intersect the
    // non-adjacent faces across it and `complete = true` can invert the holes.
    // Defeature that vanishing face from `sharp`, move the remaining faces, and
    // prove every vertex of the result lies behind the dropped face's moved plane.
    bool usedDroppedFaceFallback = false;
    if (made == nullptr && distance > 0 && moved.Extent() >= 2) {
        for (TopTools_ListIteratorOfListOfShape dropIt(moved);
             dropIt.More() && !usedDroppedFaceFallback; dropIt.Next()) {
            if (CFAbsoluteTimeGetCurrent() >= endTime) {
                return fail(@"it took too long (the offset exceeded the kernel deadline)");
            }
            const TopoDS_Face dropFace = TopoDS::Face(dropIt.Value());
            gp_Pnt pMoved;
            gp_Vec n;
            try {
                BRepAdaptor_Surface dropSurf(dropFace, Standard_False);
                if (dropSurf.GetType() != GeomAbs_Plane) continue;
                TopoDS_Face orientedDrop = dropFace;
                for (TopExp_Explorer fx(sharp, TopAbs_FACE); fx.More(); fx.Next()) {
                    if (fx.Current().IsSame(dropFace)) {
                        orientedDrop = TopoDS::Face(fx.Current());
                        break;
                    }
                }
                double u0 = 0, u1 = 0, v0 = 0, v1 = 0;
                BRepTools::UVBounds(orientedDrop, u0, u1, v0, v1);
                gp_Pnt p0;
                gp_Vec nVec;
                BRepGProp_Face(orientedDrop).Normal((u0 + u1) / 2, (v0 + v1) / 2, p0, nVec);
                if (nVec.Magnitude() < 1e-12) continue;
                n = gp_Vec(gp_Dir(nVec));
                const double probe = std::max(1e-5, std::min(1e-3, 0.01 * fabs(distance)));
                BRepClass3d_SolidClassifier clsPlus(sharp, p0.Translated(n * probe), 1e-7);
                BRepClass3d_SolidClassifier clsMinus(sharp, p0.Translated(-n * probe), 1e-7);
                if (clsPlus.State() == TopAbs_IN && clsMinus.State() == TopAbs_OUT) {
                    n = -n;
                }
                pMoved = p0.Translated(n * distance);
            } catch (...) {
                continue;
            }

            BRepAlgoAPI_Defeaturing defeat2;
            defeat2.SetShape(sharp);
            defeat2.AddFaceToRemove(dropFace);
            {
                M3DDeadlineProgress *deadline2 =
                    new M3DDeadlineProgress(std::max(0.0, endTime - CFAbsoluteTimeGetCurrent()));
                Handle(Message_ProgressIndicator) progress2(deadline2);
                defeat2.Build(progress2->Start());
                if (deadline2->Fired()) {
                    return fail(@"it took too long (the offset exceeded the kernel deadline)");
                }
            }
            if (!defeat2.IsDone() || defeat2.HasErrors()) continue;
            const TopoDS_Shape sharp2 = defeat2.Shape();

            TopTools_ListOfShape moved2;
            TopTools_IndexedMapOfShape moved2Map;
            for (TopTools_ListIteratorOfListOfShape it(moved); it.More(); it.Next()) {
                if (it.Value().IsSame(dropFace)) continue;
                try {
                    const TopTools_ListOfShape &mod = defeat2.Modified(it.Value());
                    if (!mod.IsEmpty()) {
                        for (TopTools_ListIteratorOfListOfShape m(mod); m.More(); m.Next()) {
                            if (moved2Map.Add(m.Value())) moved2.Append(m.Value());
                        }
                    } else if (!defeat2.IsDeleted(it.Value())) {
                        if (moved2Map.Add(it.Value())) moved2.Append(it.Value());
                    }
                } catch (...) {
                    if (moved2Map.Add(it.Value())) moved2.Append(it.Value());
                }
            }
            if (moved2.IsEmpty()) continue;

            TopoDS_Shape candidate, checked;
            bool built = false;
            if (moved2.Extent() == 1) {
                std::unique_ptr<BRepFeat_MakePrism> localPrism2;
                std::unique_ptr<BRepTools_Modifier> localCopy2;
                double localArea2 = 0;
                const double sharp2Before = M3DVolume(sharp2);
                if (M3DLocalPrismPush(sharp2, TopoDS::Face(moved2.First()), distance,
                                       localPrism2, localCopy2, localArea2)
                    && extractValidOffset(localPrism2->Shape(), candidate, checked)) {
                    const double expectedDelta = localArea2 * distance;
                    const double volTol = std::max(1e-3, fabs(expectedDelta) * 1e-3);
                    if (sharp2Before <= 0
                        || fabs((M3DVolume(checked) - sharp2Before) - expectedDelta) <= volTol) {
                        built = true;
                    }
                }
            }
            if (!built) {
                M3DFaceOffsetMaker subMakers[3];
                for (int k = 0; k < 3 && !built; ++k) {
                    const double remaining = endTime - CFAbsoluteTimeGetCurrent();
                    if (remaining <= 0) {
                        return fail(@"it took too long (the offset exceeded the kernel deadline)");
                    }
                    M3DDeadlineProgress *deadline2 = new M3DDeadlineProgress(remaining);
                    Handle(Message_ProgressIndicator) progress2(deadline2);
                    const GeomAbs_JoinType join = (k == 2) ? GeomAbs_Arc : GeomAbs_Intersection;
                    const bool complete = (k == 1);
                    try {
                        subMakers[k].PerformOnFaces(sharp2, moved2, distance, 1.0e-3, join,
                                                    complete, progress2->Start());
                    } catch (...) {
                        continue;
                    }
                    if (deadline2->Fired()) {
                        return fail(@"it took too long (the offset exceeded the kernel deadline)");
                    }
                    if (!subMakers[k].IsDone() || subMakers[k].Shape().IsNull()) continue;
                    if (extractValidOffset(subMakers[k].Shape(), candidate, checked)) {
                        built = true;
                    }
                }
            }
            if (!built) continue;

            const double planeTol = 1e-3 * std::max(1.0, distance);
            bool vanished = true;
            for (TopExp_Explorer vx(checked, TopAbs_VERTEX); vx.More(); vx.Next()) {
                const gp_Pnt pt = BRep_Tool::Pnt(TopoDS::Vertex(vx.Current()));
                if (gp_Vec(pMoved, pt).Dot(n) > planeTol) {
                    vanished = false;
                    break;
                }
            }
            if (!vanished) continue;

            offset = candidate;
            usedDroppedFaceFallback = true;
        }
    }
    if (made == nullptr && !usedDroppedFaceFallback) return fail(@"the faces could not be offset this far");
    // The offset's new edges carry stale SameRange / SameParameter flags: the
    // solid checks valid in memory, but the saved blob fails the load's
    // validity gate and the body reopens as a mesh. Fix them in place.
    M3DSetSameRangeOnNewEdges(offset, sharp);
    {
        TopTools_IndexedMapOfShape sharpEdges, offsetEdges;
        TopExp::MapShapes(sharp, TopAbs_EDGE, sharpEdges);
        TopExp::MapShapes(offset, TopAbs_EDGE, offsetEdges);
        for (Standard_Integer i = 1; i <= offsetEdges.Extent(); ++i) {
            if (sharpEdges.Contains(offsetEdges(i))) continue;
            try { BRepLib::SameParameter(TopoDS::Edge(offsetEdges(i)), 1.0e-5); } catch (...) {}
        }
    }

    // Each sharp edge after the move: the edge its two faces' images share.
    auto offsetImages = [&](const TopoDS_Face &face) {
        TopTools_ListOfShape list;
        try {
            const TopTools_ListOfShape &modified = made->Modified(face);
            if (!modified.IsEmpty()) list = modified;
        } catch (...) {}
        if (list.IsEmpty()) list.Append(face);
        return list;
    };
    TopTools_IndexedDataMapOfShapeListOfShape offsetEdgeFaces;
    TopExp::MapShapesAndAncestors(offset, TopAbs_EDGE, TopAbs_FACE, offsetEdgeFaces);
    auto inList = [](const TopTools_ListOfShape &list, const TopoDS_Shape &s) {
        for (TopTools_ListIteratorOfListOfShape it(list); it.More(); it.Next()) {
            if (it.Value().IsSame(s)) return true;
        }
        return false;
    };
    // Every round that stays, re-made as a concentric cylinder cut into (or
    // filled onto) the sharp solid: when a fillet can't be made — the grown
    // round would eat a whole support, or the edge under it is gone. Null
    // when some round has no flat supports or a boolean fails.
    auto byWedges = [&]() -> TopoDS_Shape {
        TopoDS_Shape shape = offset;
        for (const Blend &b : blends) {
            const double newRadius = b.radius + b.convexity * distance;
            if (M3DRoundIsGone(newRadius, tolerance)) continue;
            if (!b.wedgeable || CFAbsoluteTimeGetCurrent() > endTime) return TopoDS_Shape();
            try {
                const TopoDS_Shape wedge = M3DConcentricRoundWedge(
                    b.axis, newRadius, b.convexity, b.nA, b.nB, b.t0, b.t1);
                if (wedge.IsNull()) return TopoDS_Shape();
                TopoDS_Shape next;
                if (b.convexity > 0) {
                    BRepAlgoAPI_Cut op;
                    M3DBuildBoolean(op, shape, wedge);
                    if (!op.IsDone() || op.HasErrors()) return TopoDS_Shape();
                    next = op.Shape();
                } else {
                    BRepAlgoAPI_Fuse op;
                    M3DBuildBoolean(op, shape, wedge);
                    if (!op.IsDone() || op.HasErrors()) return TopoDS_Shape();
                    next = op.Shape();
                }
                int count = 0;
                next = M3DExtractSingleSolid(next, count);
                if (next.IsNull()) return TopoDS_Shape();
                shape = next;
            } catch (...) {
                return TopoDS_Shape();
            }
        }
        return M3DUnified(shape);
    };
    auto wedgesOr = [&](NSString *reason) {
        const TopoDS_Shape shape = byWedges();
        return shape.IsNull() ? fail(reason) : shape;
    };
    if (usedDroppedFaceFallback) return wedgesOr(@"a round could not be put back after the offset");
    BRepFilletAPI_MakeFillet fillet(offset);
    int rounds = 0;
    bool missing = false;
    bool allWedgeable = true;
    for (const Blend &b : blends) allWedgeable = allWedgeable && b.wedgeable;
    std::vector<M3DExpectedCylinderRound> expectedRounds;
    for (const Restored &r : restored) {
        const double newRadius = r.radius + r.convexity * distance;
        if (M3DRoundIsGone(newRadius, tolerance)) continue;   // the round is gone: stays sharp
        const TopTools_ListOfShape imagesA = offsetImages(r.a), imagesB = offsetImages(r.b);
        bool found = false;
        for (Standard_Integer i = 1; i <= offsetEdgeFaces.Extent(); ++i) {
            const TopTools_ListOfShape &faces = offsetEdgeFaces(i);
            if (faces.Extent() != 2) continue;
            const bool joins = (inList(imagesA, faces.First()) && inList(imagesB, faces.Last()))
                || (inList(imagesA, faces.Last()) && inList(imagesB, faces.First()));
            if (!joins) continue;
            const TopoDS_Edge edge = TopoDS::Edge(offsetEdgeFaces.FindKey(i));
            fillet.Add(newRadius, edge);
            if (blends[r.blend].wedgeable) {
                expectedRounds.push_back({edge, blends[r.blend].axis, newRadius});
            }
            rounds += 1;
            found = true;
        }
        if (!found) {
            // The offset's history doesn't always reach the final faces (the
            // solid can come back rebuilt). Find the edge by geometry: its two
            // faces face the way the restored edge's faces did, and it is the
            // nearest such edge to where that edge was.
            try {
                const gp_Pnt was = M3DEdgeMidpoint(r.edge);
                const gp_Vec na = M3DFaceNormalNear(r.a, was), nb = M3DFaceNormalNear(r.b, was);
                double best = 1e300;
                Standard_Integer pick = 0;
                for (Standard_Integer i = 1; i <= offsetEdgeFaces.Extent(); ++i) {
                    const TopTools_ListOfShape &faces = offsetEdgeFaces(i);
                    if (faces.Extent() != 2) continue;
                    const TopoDS_Edge e = TopoDS::Edge(offsetEdgeFaces.FindKey(i));
                    if (BRep_Tool::Degenerated(e)) continue;
                    const gp_Pnt m = M3DEdgeMidpoint(e);
                    const gp_Vec f1 = M3DFaceNormalNear(TopoDS::Face(faces.First()), m);
                    const gp_Vec f2 = M3DFaceNormalNear(TopoDS::Face(faces.Last()), m);
                    const bool same = (f1.Dot(na) > 0.999 && f2.Dot(nb) > 0.999)
                        || (f1.Dot(nb) > 0.999 && f2.Dot(na) > 0.999);
                    if (!same) continue;
                    const double dd = m.Distance(was);
                    if (dd < best) { best = dd; pick = i; }
                }
                // It moved by about the offset; much farther is another edge.
                if (pick > 0 && best <= 2 * fabs(distance) + r.radius + tolerance) {
                    const TopoDS_Edge edge = TopoDS::Edge(offsetEdgeFaces.FindKey(pick));
                    fillet.Add(newRadius, edge);
                    if (blends[r.blend].wedgeable) {
                        expectedRounds.push_back({edge, blends[r.blend].axis, newRadius});
                    }
                    rounds += 1;
                    found = true;
                }
            } catch (...) {}
        }
        // Its edge is gone (a support used up by the move): the wedges below.
        if (!found) { missing = true; break; }
    }
    // A round that should stay but can't be put back: refuse, rather than
    // hand back a sharp edge the person didn't ask for.
    if (missing) return wedgesOr(@"a round could not be put back after the offset");
    TopoDS_Shape result = offset;
    if (rounds > 0) {
        M3DDeadlineProgress *deadline =
            new M3DDeadlineProgress(std::max(0.0, endTime - CFAbsoluteTimeGetCurrent()));
        Handle(Message_ProgressIndicator) progress(deadline);
        try {
            fillet.Build(progress->Start());
        } catch (...) {
            return wedgesOr(@"the round can't take its new radius here");
        }
        if (deadline->Fired()) return fail(@"it took too long (the offset exceeded the kernel deadline)");
        if (!fillet.IsDone() || fillet.NbFaultyContours() > 0 || fillet.Shape().IsNull()) {
            return wedgesOr(@"the round can't take its new radius here");
        }
        if (allWedgeable && !expectedRounds.empty()
            && !M3DFilletMatchesExpectedCylinders(fillet, expectedRounds)) {
            return wedgesOr(@"the round can't take its new radius here");
        }
        int count = 0;
        result = M3DExtractSingleSolid(fillet.Shape(), count);
        if (result.IsNull()) result = fillet.Shape();
    }
    return result;
}

// Whether some round in `chain` would reach radius zero at `distance`: the
// regime BRepOffset cannot follow, where M3DOffsetChainThroughSharp goes first.
static bool M3DChainRoundCollapses(const TopoDS_Shape &input,
                                    const TopTools_IndexedMapOfShape &faceMap,
                                    const std::set<Standard_Integer> &chain, double distance,
                                    double tolerance) {
    TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;
    TopExp::MapShapesAndAncestors(input, TopAbs_EDGE, TopAbs_FACE, edgeFaces);
    for (Standard_Integer i : chain) {
        const TopoDS_Face face = TopoDS::Face(faceMap(i));
        const double r = M3DBlendRadius(face, edgeFaces);
        if (r <= 0) continue;
        const int convexity = M3DBlendConvexity(face);
        if (convexity != 0 && M3DRoundIsGone(r + convexity * distance, tolerance)) return true;
    }
    return false;
}

+ (double)blendRadiusOfShape:(OCCTShape *)shape
                atWorldPoint:(NSData *)worldPoint
                   tolerance:(double)tolerance {
    if (shape == nil || shape->_shape.IsNull() || worldPoint.length < 3 * sizeof(double)) return 0;
    try {
        int solids = 0;
        TopoDS_Shape input = M3DExtractSingleSolid(shape->_shape, solids);
        if (input.IsNull()) input = shape->_shape;
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(input, TopAbs_FACE, faceMap);
        const std::set<Standard_Integer> picked = M3DNearestFaces(
            faceMap, (const double *)worldPoint.bytes, 1, tolerance);
        if (picked.empty()) return 0;
        TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;
        TopExp::MapShapesAndAncestors(input, TopAbs_EDGE, TopAbs_FACE, edgeFaces);
        return M3DBlendRadius(TopoDS::Face(faceMap(*picked.begin())), edgeFaces);
    } catch (...) {
        return 0;
    }
}

+ (nullable NSData *)blendAxisOfShape:(OCCTShape *)shape
                         atWorldPoint:(NSData *)worldPoint
                            tolerance:(double)tolerance {
    if (shape == nil || shape->_shape.IsNull() || worldPoint.length < 3 * sizeof(double)) return nil;
    try {
        int solids = 0;
        TopoDS_Shape input = M3DExtractSingleSolid(shape->_shape, solids);
        if (input.IsNull()) input = shape->_shape;
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(input, TopAbs_FACE, faceMap);
        const std::set<Standard_Integer> picked = M3DNearestFaces(
            faceMap, (const double *)worldPoint.bytes, 1, tolerance);
        if (picked.empty()) return nil;
        const TopoDS_Face face = TopoDS::Face(faceMap(*picked.begin()));
        TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;
        TopExp::MapShapesAndAncestors(input, TopAbs_EDGE, TopAbs_FACE, edgeFaces);
        if (M3DBlendRadius(face, edgeFaces) <= 0) return nil;
        BRepAdaptor_Surface surface(face);
        if (surface.GetType() != GeomAbs_Cylinder) return nil;
        const gp_Ax1 axis = surface.Cylinder().Axis();
        const gp_Pnt o = axis.Location();
        const gp_Vec along(axis.Direction());
        Bnd_Box box;
        BRepBndLib::Add(face, box);
        double x0, y0, z0, x1, y1, z1;
        box.Get(x0, y0, z0, x1, y1, z1);
        double lo = 1e300, hi = -1e300;
        for (int c = 0; c < 8; ++c) {
            const gp_Pnt p((c & 1) ? x1 : x0, (c & 2) ? y1 : y0, (c & 4) ? z1 : z0);
            const double t = gp_Vec(o, p).Dot(along);
            lo = std::min(lo, t);
            hi = std::max(hi, t);
        }
        if (!(hi > lo)) return nil;
        const gp_Pnt a = o.Translated(along * lo), b = o.Translated(along * hi);
        const double out[6] = {a.X(), a.Y(), a.Z(), b.X(), b.Y(), b.Z()};
        return [NSData dataWithBytes:out length:sizeof(out)];
    } catch (...) {
        return nil;
    }
}

static OCCTReblendPlan *M3DPrepareReblendPlan(OCCTShape *shape,
                                              NSData *worldPoints,
                                              double tolerance,
                                              double deadlineSeconds,
                                              OCCTOpStatus *status,
                                              bool countPlanBuild) {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || shape->_shape.IsNull()) return nil;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) {
        M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"no face was picked");
        return nil;
    }
    const double endTime = CFAbsoluteTimeGetCurrent()
        + (deadlineSeconds > 0 ? deadlineSeconds : kM3DOpDeadlineSeconds);
    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopoDS_Shape &input = M3DCachedInputSolid(shape);
        const TopTools_IndexedMapOfShape &faceMap = M3DCachedFaceMap(shape);
        const TopTools_IndexedDataMapOfShapeListOfShape &edgeFaces = M3DCachedInputEdgeFaces(shape);

        // The picked blends, then every blend of the same radius tangent to
        // them (a round that runs on around a corner is one round).
        const std::set<Standard_Integer> picked = M3DNearestFaces(
            faceMap, (const double *)worldPoints.bytes, count, tolerance);
        if (picked.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"no face within tolerance of the pick");
            return nil;
        }
        double oldRadius = 0;
        std::set<Standard_Integer> blends;
        std::vector<Standard_Integer> queue;
        for (Standard_Integer i : picked) {
            const double r = M3DBlendRadius(TopoDS::Face(faceMap(i)), edgeFaces);
            if (r <= 0) {
                M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"the picked face is not a fillet");
                return nil;
            }
            oldRadius = std::max(oldRadius, r);
            blends.insert(i);
            queue.push_back(i);
        }
        while (!queue.empty()) {
            const Standard_Integer fi = queue.back();
            queue.pop_back();
            const TopoDS_Face face = TopoDS::Face(faceMap(fi));
            const double r = M3DBlendRadius(face, edgeFaces);
            for (TopExp_Explorer ex(face, TopAbs_EDGE); ex.More(); ex.Next()) {
                const TopoDS_Edge edge = TopoDS::Edge(ex.Current());
                if (!edgeFaces.Contains(edge)) continue;
                for (TopTools_ListIteratorOfListOfShape it(edgeFaces.FindFromKey(edge)); it.More(); it.Next()) {
                    const Standard_Integer oi = faceMap.FindIndex(it.Value());
                    if (oi == 0 || blends.count(oi) != 0) continue;
                    const TopoDS_Face other = TopoDS::Face(it.Value());
                    if (!M3DTangentAlong(edge, face, other)) continue;
                    const double ro = M3DBlendRadius(other, edgeFaces);
                    if (ro <= 0 || fabs(ro - r) > 1e-4 * std::max(1.0, r)) continue;
                    blends.insert(oi);
                    queue.push_back(oi);
                }
            }
        }
        // The faces the blends round: tangent neighbours that are not blends.
        std::vector<TopoDS_Face> supports;
        for (Standard_Integer i : blends) {
            std::vector<TopoDS_Face> own;
            M3DBlendRadius(TopoDS::Face(faceMap(i)), edgeFaces, &own);
            for (const TopoDS_Face &f : own) {
                if (blends.count(faceMap.FindIndex(f)) != 0) continue;
                bool seen = false;
                for (const TopoDS_Face &g : supports) seen = seen || g.IsSame(f);
                if (!seen) supports.push_back(f);
            }
        }
        if (supports.size() < 2) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"the picked face is not a fillet");
            return nil;
        }

        // Remove the blends: the supports extend back to their sharp edges.
        TopTools_ListOfShape toRemove;
        for (Standard_Integer i : blends) toRemove.Append(faceMap(i));
        BRepAlgoAPI_Defeaturing defeat;
        defeat.SetShape(input);
        defeat.AddFacesToRemove(toRemove);
        {
            M3DDeadlineProgress *deadline =
                new M3DDeadlineProgress(std::max(0.0, endTime - CFAbsoluteTimeGetCurrent()));
            Handle(Message_ProgressIndicator) progress(deadline);
            defeat.Build(progress->Start());
            if (deadline->Fired()) {
                M3DSetStatus(status, OCCTOpCodeTimedOut,
                              @"it took too long (the offset exceeded the kernel deadline) — try a smaller radius");
                return nil;
            }
        }
        if (!defeat.IsDone() || defeat.HasErrors()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused, @"the fillet could not be removed to re-make it");
            return nil;
        }
        const TopoDS_Shape sharp = defeat.Shape();

        // The restored sharp edges: shared by the images of two supports,
        // new in the healed solid, and lying where a removed blend was (a
        // 90° round's edge is 0.41 r from it) — the supports' other mutual
        // edges, rebuilt by the heal too, are far from any blend.
        std::vector<TopTools_ListOfShape> images;
        for (const TopoDS_Face &f : supports) {
            TopTools_ListOfShape list;
            try {
                const TopTools_ListOfShape &modified = defeat.Modified(f);
                if (!modified.IsEmpty()) list = modified;
                else if (!defeat.IsDeleted(f)) list.Append(f);
            } catch (...) {
                list.Append(f);
            }
            images.push_back(list);
        }
        auto supportOf = [&](const TopoDS_Shape &face) -> int {
            for (size_t j = 0; j < images.size(); ++j) {
                for (TopTools_ListIteratorOfListOfShape it(images[j]); it.More(); it.Next()) {
                    if (it.Value().IsSame(face)) return (int)j;
                }
            }
            return -1;
        };
        std::vector<M3DPreparedReblendSpec> specs;
        bool allGeomValid = true;
        auto supportIndexInList = [&](const TopoDS_Face &f) -> int {
            for (size_t j = 0; j < supports.size(); ++j) {
                if (supports[j].IsSame(f)) return (int)j;
            }
            return -1;
        };
        for (Standard_Integer i : blends) {
            const TopoDS_Face face = TopoDS::Face(faceMap(i));
            std::vector<TopoDS_Face> own;
            const double r = M3DBlendRadius(face, edgeFaces, &own);
            const int convexity = M3DBlendConvexity(face);
            M3DPreparedReblendSpec spec;
            spec.faceIndex = i;
            spec.oldRadius = r;
            spec.convexity = convexity;
            if (own.size() == 2) {
                spec.s0 = supportIndexInList(own[0]);
                spec.s1 = supportIndexInList(own[1]);
            }
            if (r > 0 && convexity != 0 && M3DRoundGeometryOf(face, own, spec.geom)) {
                spec.geomValid = true;
            } else {
                allGeomValid = false;
            }
            specs.push_back(spec);
        }

        TopTools_IndexedMapOfShape localOldEdges;
        const TopTools_IndexedMapOfShape *oldEdgesPtr = nullptr;
        if (input.IsSame(shape->_shape)) {
            oldEdgesPtr = &M3DCachedEdgeMap(shape);
        } else {
            TopExp::MapShapes(input, TopAbs_EDGE, localOldEdges);
            oldEdgesPtr = &localOldEdges;
        }
        const TopTools_IndexedMapOfShape &oldEdges = *oldEdgesPtr;
        TopTools_IndexedDataMapOfShapeListOfShape sharpEdgeFaces;
        TopExp::MapShapesAndAncestors(sharp, TopAbs_EDGE, TopAbs_FACE, sharpEdgeFaces);
        TopoDS_Compound removed;
        BRep_Builder builder;
        builder.MakeCompound(removed);
        for (Standard_Integer i : blends) builder.Add(removed, faceMap(i));
        std::vector<TopoDS_Edge> restored;
        std::vector<long> restoredOwners;
        for (Standard_Integer i = 1; i <= sharpEdgeFaces.Extent(); ++i) {
            const TopoDS_Edge edge = TopoDS::Edge(sharpEdgeFaces.FindKey(i));
            if (oldEdges.Contains(edge) || BRep_Tool::Degenerated(edge)) continue;
            const TopTools_ListOfShape &faces = sharpEdgeFaces(i);
            if (faces.Extent() != 2) continue;
            const int a = supportOf(faces.First()), b = supportOf(faces.Last());
            if (a < 0 || b < 0 || a == b) continue;
            gp_Pnt mid;
            try {
                BRepAdaptor_Curve curve(edge);
                mid = curve.Value((curve.FirstParameter() + curve.LastParameter()) / 2);
                BRepExtrema_DistShapeShape dist(BRepBuilderAPI_MakeVertex(mid).Shape(), removed);
                if (!dist.IsDone() || dist.Value() > 0.6 * oldRadius + tolerance) continue;
            } catch (...) {
                continue;
            }
            restored.push_back(edge);
            long owner = -1;
            if (allGeomValid) {
                double best = 1e300;
                for (size_t k = 0; k < specs.size(); ++k) {
                    const bool matchesSupports = (specs[k].s0 == a && specs[k].s1 == b)
                        || (specs[k].s0 == b && specs[k].s1 == a);
                    if (!matchesSupports) continue;
                    double d = 0;
                    try {
                        BRepExtrema_DistShapeShape dist(
                            BRepBuilderAPI_MakeVertex(mid).Shape(), faceMap(specs[k].faceIndex));
                        d = dist.IsDone() ? dist.Value() : 1e299;
                    } catch (...) {
                        d = 1e299;
                    }
                    if (d < best) { best = d; owner = (long)k; }
                }
            }
            restoredOwners.push_back(owner);
        }
        if (restored.empty()) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused, @"the edge under the fillet could not be found");
            return nil;
        }
#if DEBUG
        if (countPlanBuild) gM3DDebugDragPlanBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        OCCTReblendPlan *plan = [OCCTReblendPlan new];
        plan->_shape = shape;
        plan->_sharp = sharp;
        plan->_restored = std::move(restored);
        plan->_specs = std::move(specs);
        plan->_restoredOwners = std::move(restoredOwners);
        plan->_allGeomValid = allGeomValid;
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        return plan;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTReblendPlan *)prepareReblendPlanForShape:(OCCTShape *)shape
                                           atWorldPoints:(NSData *)worldPoints
                                               tolerance:(double)tolerance
                                         deadlineSeconds:(double)deadlineSeconds
                                                  status:(nullable OCCTOpStatus *)status {
    return M3DPrepareReblendPlan(shape, worldPoints, tolerance, deadlineSeconds, status, true);
}

+ (nullable OCCTShape *)reblendedShapeWithPlan:(OCCTReblendPlan *)plan
                                        radius:(double)radius
                               deadlineSeconds:(double)deadlineSeconds
                                        status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (plan == nil || plan->_shape == nil || plan->_sharp.IsNull()) return nil;
    if (!std::isfinite(radius) || radius <= 1e-7) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"the blend radius must have a positive value");
        return nil;
    }
    const double endTime = CFAbsoluteTimeGetCurrent()
        + (deadlineSeconds > 0 ? deadlineSeconds : kM3DOpDeadlineSeconds);
    try {
        std::vector<gp_Ax1> expectedAxes(plan->_specs.size());
        bool allWedgeable = plan->_allGeomValid;
        if (allWedgeable) {
            for (size_t k = 0; k < plan->_specs.size(); ++k) {
                const M3DPreparedReblendSpec &spec = plan->_specs[k];
                if (!spec.geomValid || !M3DShiftedRoundAxis(spec.geom, spec.oldRadius, radius,
                                                            spec.convexity, expectedAxes[k])) {
                    allWedgeable = false;
                    break;
                }
            }
        }
        std::vector<M3DExpectedCylinderRound> expectedRounds;
        if (allWedgeable) {
            for (size_t j = 0; j < plan->_restored.size(); ++j) {
                const long owner = j < plan->_restoredOwners.size() ? plan->_restoredOwners[j] : -1;
                if (owner >= 0 && (size_t)owner < expectedAxes.size()) {
                    expectedRounds.push_back({plan->_restored[j], expectedAxes[(size_t)owner], radius});
                }
            }
        }

        // When the fillet can't be made — the bigger round is wider than a
        // support (a bevel) beside it — each round is cut in directly: same
        // supports, its axis moved to sit `radius` from both, and the
        // cylinder runs on into whatever face it meets. Only
        // cylindrical rounds between two flat faces; null otherwise.
        auto byWedges = [&]() -> TopoDS_Shape {
            if (!allWedgeable) return TopoDS_Shape();
            TopoDS_Shape out = plan->_sharp;
            for (size_t k = 0; k < plan->_specs.size(); ++k) {
                if (CFAbsoluteTimeGetCurrent() > endTime) return TopoDS_Shape();
                const M3DPreparedReblendSpec &spec = plan->_specs[k];
                try {
                    const TopoDS_Shape wedge = M3DConcentricRoundWedge(
                        expectedAxes[k], radius, spec.convexity,
                        spec.geom.nA, spec.geom.nB, spec.geom.t0, spec.geom.t1);
                    if (wedge.IsNull()) return TopoDS_Shape();
                    TopoDS_Shape next;
                    if (spec.convexity > 0) {
                        BRepAlgoAPI_Cut op;
                        M3DBuildBoolean(op, out, wedge);
                        if (!op.IsDone() || op.HasErrors()) return TopoDS_Shape();
                        next = op.Shape();
                    } else {
                        BRepAlgoAPI_Fuse op;
                        M3DBuildBoolean(op, out, wedge);
                        if (!op.IsDone() || op.HasErrors()) return TopoDS_Shape();
                        next = op.Shape();
                    }
                    int n = 0;
                    next = M3DExtractSingleSolid(next, n);
                    if (next.IsNull()) return TopoDS_Shape();
                    out = next;
                } catch (...) {
                    return TopoDS_Shape();
                }
            }
            return M3DUnified(out);
        };
        BRepFilletAPI_MakeFillet fillet(plan->_sharp);
        for (const TopoDS_Edge &edge : plan->_restored) fillet.Add(radius, edge);
        bool filleted = false;
        {
            M3DDeadlineProgress *deadline =
                new M3DDeadlineProgress(std::max(0.0, endTime - CFAbsoluteTimeGetCurrent()));
            Handle(Message_ProgressIndicator) progress(deadline);
            try {
                fillet.Build(progress->Start());
                filleted = !deadline->Fired() && fillet.IsDone()
                    && fillet.NbFaultyContours() == 0 && !fillet.Shape().IsNull();
            } catch (...) {
                filleted = false;
            }
            if (deadline->Fired()) {
                M3DSetStatus(status, OCCTOpCodeTimedOut,
                              @"it took too long (the offset exceeded the kernel deadline) — try a smaller radius");
                return nil;
            }
        }
        if (filleted && allWedgeable && expectedRounds.size() == plan->_restored.size()
            && !M3DFilletMatchesExpectedCylinders(fillet, expectedRounds)) {
            filleted = false;
        }
        TopoDS_Shape result;
        if (filleted) {
            int solidCount = 0;
            result = M3DExtractSingleSolid(fillet.Shape(), solidCount);
            if (result.IsNull()) result = fillet.Shape();
        } else {
            result = byWedges();
            if (result.IsNull()) {
                M3DSetStatus(status, OCCTOpCodeKernelRefused, @"the fillet can't take this radius here");
                return nil;
            }
        }
        if (M3DShouldSkipValidation()) {
            if (result.IsNull() || !(M3DVolume(result) > 0)) {
                M3DSetStatus(status, OCCTOpCodeInvalidResult,
                              @"the resulting body wouldn't be valid");
                return nil;
            }
            M3DSetStatus(status, OCCTOpCodeOK, nil);
            return M3DNoteToleranceInputs(M3DWrapUncheckedShape(result), {&plan->_sharp});
        }
        const TopoDS_Shape valid = M3DHealAndValidate(result);
        if (valid.IsNull() || !(M3DVolume(valid) > 0)) {
            M3DSetStatus(status, OCCTOpCodeInvalidResult,
                          @"the resulting body wouldn't be valid");
            return nil;
        }
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        return M3DWrapValidShape(valid);
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTShape *)reblendedShape:(OCCTShape *)shape
                         atWorldPoints:(NSData *)worldPoints
                                radius:(double)radius
                             tolerance:(double)tolerance
                       deadlineSeconds:(double)deadlineSeconds
                                status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || shape->_shape.IsNull()) return nil;
    if (!std::isfinite(radius) || radius <= 1e-7) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"the blend radius must have a positive value");
        return nil;
    }
    const double start = CFAbsoluteTimeGetCurrent();
    const double totalBudget = deadlineSeconds > 0 ? deadlineSeconds : kM3DOpDeadlineSeconds;
    OCCTReblendPlan *plan = M3DPrepareReblendPlan(
        shape, worldPoints, tolerance, totalBudget, status, false);
    if (plan == nil) return nil;
    const double elapsed = CFAbsoluteTimeGetCurrent() - start;
    const double remaining = std::max(0.001, totalBudget - elapsed);
    return [self reblendedShapeWithPlan:plan radius:radius
                        deadlineSeconds:remaining status:status];
}

+ (NSData *)offsetFaceIndicesOfShape:(OCCTShape *)shape
                       atWorldPoints:(NSData *)worldPoints
                           tolerance:(double)tolerance
                      includeTangent:(BOOL)includeTangent {
    NSMutableData *out = [NSMutableData data];
    if (shape == nil || shape->_shape.IsNull()) return out;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) return out;
    try {
        const TopoDS_Shape &input = M3DCachedInputSolid(shape);
        const TopTools_IndexedMapOfShape &faceMap = M3DCachedFaceMap(shape);
        std::set<Standard_Integer> picked = M3DNearestFaces(
            faceMap, (const double *)worldPoints.bytes, count, tolerance);
        if (includeTangent && !picked.empty()) {
            picked = M3DTangentChain(input, faceMap, picked, &M3DCachedInputEdgeFaces(shape));
        }
        for (Standard_Integer i : picked) {
            const int32_t v = (int32_t)i;
            [out appendBytes:&v length:sizeof(v)];
        }
    } catch (...) {
        [out setLength:0];
    }
    return out;
}

static OCCTShape *M3DOffsetFacesPrepared(OCCTShape *sourceShape,
                                          const TopoDS_Shape &input,
                                          const TopTools_IndexedMapOfShape &faceMap,
                                          const TopTools_IndexedDataMapOfShapeListOfShape &inputEdgeFaces,
                                          const std::set<Standard_Integer> &picked,
                                          const TopoDS_Face &pickedFace,
                                          const TopTools_ListOfShape &faces,
                                          double before,
                                          double distance,
                                          double tolerance,
                                          BOOL includeTangent,
                                          double deadlineSeconds,
                                          OCCTOpStatus *status,
                                          OCCTShapeHistory *history) {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    const double endTime = CFAbsoluteTimeGetCurrent()
        + (deadlineSeconds > 0 ? deadlineSeconds : kM3DOpDeadlineSeconds);
    if (sourceShape == nil || input.IsNull()) return nil;
    M3DValidateForHistoryScope validateForHistory(history != nil);
    if (!std::isfinite(distance) || fabs(distance) < 1e-7) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"the offset distance is zero");
        return nil;
    }

    try {
        TopoDS_Vertex witness;
        double witnessMargin = 0;
        const bool hasWitness = M3DPushWitness(input, pickedFace, faces, distance,
                                                tolerance, witness, witnessMargin);
        auto keepsBody = [&](const TopoDS_Shape &shape) -> bool {
            return !hasWitness || M3DKeepsWitness(shape, witness, witnessMargin);
        };

        // Candidates, in order. Each is CHECKED before it is taken: OCCT can
        // report done on an invalid, inside-out solid (the corners of a
        // chamfered box with adjacent-only intersection, 2026-12-03), and a
        // later candidate often builds what an earlier one botched.
        //   1. intersection joins, adjacent faces only (when `preferLocal` is on,
        //      avoiding global intersection; else complete first);
        //   2. intersection joins, COMPLETE intersection — extends and trims
        //      the neighbours, corners where several faces meet included;
        //   3. arc joins (robust on curved walls);
        //   4. after splitting a fillet's C0 knots (BRepOffset refuses C0
        //      outright; no point moves), complete intersection again.
        M3DFaceOffsetMaker makers[4];
        M3DFaceOffsetMaker *made = nullptr;
        TopoDS_Shape result, valid;
        bool resultValidated = false;
        int code = -1;
        // Any candidate refusing with C0Geometry is what the split cures.
        bool sawC0 = false;
        // Why the last candidate that DID build was turned down.
        NSString *rejected = nil;
        Handle(BRepTools_History) splitHistory;

        const bool skipValidation = M3DShouldSkipValidation();
        auto acceptShape = [&](const TopoDS_Shape &built, bool recordRejection,
                               bool forceValidate = false) -> bool {
            auto reject = [&](NSString *reason) {
                if (recordRejection) rejected = reason;
                return false;
            };
            int solidCount = 0;
            TopoDS_Shape solid = M3DExtractSingleSolid(built, solidCount);
            if (solid.IsNull()) {
                // Skin mode can hand back the closed shell rather than its solid.
                TopExp_Explorer shells(built, TopAbs_SHELL);
                if (shells.More()) {
                    BRepBuilderAPI_MakeSolid mkSolid(TopoDS::Shell(shells.Current()));
                    if (mkSolid.IsDone()) solid = mkSolid.Solid();
                }
            }
            if (solid.IsNull()) return reject(@"the offset did not close into one solid");
            const bool shouldValidate = !skipValidation || forceValidate;
            const TopoDS_Shape checked = shouldValidate ? M3DHealAndValidate(solid) : solid;
            if (checked.IsNull()) return reject(@"the offset solid failed validity checking");
            // Along the outward normal a positive offset can only add
            // material and a negative one only remove it.
            const double after = M3DVolume(checked);
            if (!(after > 0)) return reject(@"the offset removed the whole body");
            if (before > 0) {
                const bool unchanged = fabs(after - before) <= before * 1e-9;
                const bool wrongWay = distance > 0 ? (after < before) : (after > before);
                if (unchanged || wrongWay) {
                    return reject(@"the offset turned the faces inside out");
                }
            }
            if (!keepsBody(checked)) return reject(@"the offset kept the wrong piece of the body");
            result = solid;
            valid = checked;
            resultValidated = shouldValidate;
            return true;
        };
        auto accept = [&](M3DFaceOffsetMaker &maker) -> bool {
            // BRepOffset relies on M3DHealAndValidate to reject invalid
            // local-intersection solids so full-intersection fallback runs.
            return acceptShape(maker.Shape(), /*recordRejection*/true, /*forceValidate*/true);
        };
        // One deadline for the whole op: once it passes, no further attempt
        // starts (code -3).
        auto attempt = [&](M3DFaceOffsetMaker &maker, const TopoDS_Shape &solid,
                           const TopTools_ListOfShape &which, GeomAbs_JoinType join,
                           bool complete) -> bool {
            const double remaining = endTime - CFAbsoluteTimeGetCurrent();
            if (code == -3 || remaining <= 0 || M3DIsThreadCancelled()) {
                code = -3;
                return false;
            }
            M3DDeadlineProgress *deadline = new M3DDeadlineProgress(remaining);
            Handle(Message_ProgressIndicator) progress(deadline);
            try {
                maker.PerformOnFaces(solid, which, distance, 1.0e-3, join, complete,
                                     progress->Start());
            } catch (...) {
                code = deadline->Fired() ? -3 : -2;
                return false;
            }
            if (deadline->Fired()) {
                code = -3;
                return false;
            }
            if (maker.IsDone() && !maker.Shape().IsNull()) {
                try {
                    return accept(maker);
                } catch (...) {
                    rejected = @"the offset solid failed validity checking";
                    return false;
                }
            }
            code = maker.ErrorCode();
            if (code == (int)BRepOffset_C0Geometry) sawC0 = true;
            return false;
        };
        // A round in the chain taken through zero radius (or a chain with
        // rounds BRepOffset refuses): rounds off, faces moved, rounds back.
        bool throughSharp = false;
        bool sharpTried = false;   // it is deterministic: never run it twice
        auto trySharp = [&]() -> bool {
            if (M3DIsThreadCancelled()) {
                code = -3;
                return false;
            }
            if (!includeTangent || code == -3 || sharpTried) return false;
            sharpTried = true;
            NSString *why = nil;
            const TopoDS_Shape shape = M3DOffsetChainThroughSharp(
                input, faceMap, picked, distance, tolerance, endTime, &why,
                &inputEdgeFaces);
            if (shape.IsNull()) {
                if (why != nil && [why hasPrefix:@"it took too long"]) code = -3;
                return false;
            }
            const TopoDS_Shape checked = skipValidation ? shape : M3DHealAndValidate(shape);
            const double after = checked.IsNull() ? 0 : M3DVolume(checked);
            // A reason BRepOffset already gave stays: it is the one that
            // describes the ordinary offset (review on PR #37).
            if (checked.IsNull() || !(after > 0)) {
                if (rejected == nil) rejected = @"the offset solid failed validity checking";
                return false;
            }
            if (before > 0 && (distance > 0 ? after <= before : after >= before)) {
                if (rejected == nil) rejected = @"the offset turned the faces inside out";
                return false;
            }
            if (!keepsBody(checked)) {
                if (rejected == nil) rejected = @"the offset kept the wrong piece of the body";
                return false;
            }
            result = shape;
            valid = checked;
            resultValidated = !skipValidation;
            throughSharp = true;
            return true;
        };
        std::unique_ptr<BRepFeat_MakePrism> localPrism;
        std::unique_ptr<BRepTools_Modifier> localCopy;
#if DEBUG
        const bool localPrismEnabled = gM3DOffsetLocalPrismEnabled.load(std::memory_order_relaxed);
#else
        const bool localPrismEnabled = true;
#endif
        // BRepFeat_MakePrism::Perform(double) has no Message_ProgressRange
        // overload in OCCT, so pre/post endTime checks enforce the deadline
        // boundary (matching M3DPlanarPushByCut).
        if (localPrismEnabled && picked.size() == 1 && !pickedFace.IsNull()) {
            if (CFAbsoluteTimeGetCurrent() >= endTime || M3DIsThreadCancelled()) {
                code = -3;
            } else {
                double localFaceArea = 0;
                if (M3DLocalPrismPush(input, pickedFace, distance, localPrism, localCopy, localFaceArea)
                    && acceptShape(localPrism->Shape(), /*recordRejection*/false)) {
                    const double expectedDelta = localFaceArea * distance;
                    const double volTol = std::max(1e-3, fabs(expectedDelta) * 1e-3);
                    if (CFAbsoluteTimeGetCurrent() >= endTime || M3DIsThreadCancelled()) {
                        result = TopoDS_Shape();
                        valid = TopoDS_Shape();
                        localPrism.reset();
                        localCopy.reset();
                        code = -3;
                    } else if (fabs((M3DVolume(valid) - before) - expectedDelta) <= volTol) {
#if DEBUG
                        gM3DOffsetLocalPrismHits.fetch_add(1, std::memory_order_relaxed);
#endif
                    } else {
                        result = TopoDS_Shape();
                        valid = TopoDS_Shape();
                        localPrism.reset();
                        localCopy.reset();
                    }
                } else {
                    localPrism.reset();
                    localCopy.reset();
                }
            }
        }
#if DEBUG
        const bool preferLocal = gM3DOffsetPreferLocalIntersection.load(std::memory_order_relaxed);
#else
        const bool preferLocal = true;
#endif
        const bool firstComplete = !preferLocal;
        if (localPrism) {
            // taken
        } else if (code != -3 && includeTangent && M3DChainRoundCollapses(input, faceMap, picked, distance, tolerance)
            && trySharp()) {
            // taken
        } else if (attempt(makers[0], input, faces, GeomAbs_Intersection, firstComplete)) {
            made = &makers[0];
        } else if (attempt(makers[1], input, faces, GeomAbs_Intersection, !firstComplete)) {
            made = &makers[1];
        } else if (attempt(makers[2], input, faces, GeomAbs_Arc, false)) {
            made = &makers[2];
        } else if (sawC0 && code != -3) {
            const TopoDS_Shape split = M3DSplitAtC0(input, splitHistory);
            if (!split.IsNull()) {
                TopTools_ListOfShape splitFaces;
                for (TopTools_ListIteratorOfListOfShape it(faces); it.More(); it.Next()) {
                    for (const TopoDS_Shape &piece : M3DImagesThrough(splitHistory, it.Value())) {
                        splitFaces.Append(piece);
                    }
                }
                if (attempt(makers[3], split, splitFaces, GeomAbs_Intersection, true)) {
                    made = &makers[3];
                    M3DSetSameRangeOnNewEdges(made->Shape(), input);
                }
            }
        }
        if (!localPrism && made == nullptr && !throughSharp && code != -3) trySharp();
        // A flat face pushed in past what BRepOffset can follow: cut instead.
        std::unique_ptr<BRepAlgoAPI_Cut> pushCut;
        if (!localPrism && made == nullptr && !throughSharp && code != -3 && !M3DIsThreadCancelled() && !pickedFace.IsNull()) {
            const TopoDS_Shape cutShape = M3DPlanarPushByCut(
                input, pickedFace, distance, tolerance, pushCut);
            if (M3DIsThreadCancelled()) {
                code = -3;
                pushCut.reset();
            } else if (!cutShape.IsNull()) {
                int solidCount = 0;
                TopoDS_Shape solid = M3DExtractSingleSolid(cutShape, solidCount);
                const TopoDS_Shape checked = solid.IsNull()
                    ? TopoDS_Shape()
                    : (skipValidation ? solid : M3DHealAndValidate(solid));
                const double after = checked.IsNull() ? 0 : M3DVolume(checked);
                if (!checked.IsNull() && after > 0 && (before <= 0 || after < before)
                    && keepsBody(checked)) {
                    result = solid;
                    valid = checked;
                    resultValidated = !skipValidation;
                } else {
                    pushCut.reset();
                }
            } else {
                pushCut.reset();
            }
        }
        if (made == nullptr && !localPrism && !pushCut && !throughSharp) {
            const bool built = rejected != nil;
            M3DSetStatus(status,
                          code == -3 ? OCCTOpCodeTimedOut
                          : built ? OCCTOpCodeInvalidResult : OCCTOpCodeKernelRefused,
                          code == -3
                ? @"it took too long (the offset exceeded the kernel deadline) — try a smaller distance or fewer faces"
                : built ? rejected
                : code == -2
                ? @"the faces could not be offset this far (OCCT offset threw)"
                : [NSString stringWithFormat:
                   @"the faces could not be offset this far (OCCT offset: %s)",
                   M3DOffsetErrorName(code)]);
            return nil;
        }

        M3DSetStatus(status, OCCTOpCodeOK, nil);
        if (history != nil) {
            std::vector<M3DHistEdge> histEdges;
            if (throughSharp) {
                // Three makers deep: names re-resolve by geometry instead.
            } else if (localPrism) {
                M3DCollectMakerHistoryThroughCopy(*localPrism, input, *localCopy, histEdges);
                const Standard_Integer pickedIndex = faceMap.FindIndex(pickedFace);
                if (pickedIndex > 0) {
                    try {
                        const TopTools_ListOfShape &lastFaces = localPrism->LastShape();
                        for (TopTools_ListIteratorOfListOfShape it(lastFaces); it.More(); it.Next()) {
                            histEdges.push_back({it.Value(), 0, 0, (int32_t)pickedIndex, 1});
                        }
                    } catch (...) {
                        // No LastShape reported.
                    }
                }
            } else if (made == nullptr) {
                M3DCollectMakerHistory(*pushCut, {input}, histEdges);
            } else if (made == &makers[3]) {
                M3DCollectMakerHistoryThrough(*made, input, splitHistory, histEdges);
            } else {
                M3DCollectMakerHistory(*made, {input}, histEdges);
            }
            M3DFillHistory(history, histEdges, {input}, Handle(BRepTools_History)(),
                            valid, /*truncatedByHeal*/ !valid.IsSame(result));
        }
        return resultValidated ? M3DWrapValidShape(valid)
                               : M3DNoteToleranceInputs(M3DWrapUncheckedShape(valid), {&input});
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTOffsetFacePlan *)prepareOffsetFacePlanForShape:(OCCTShape *)shape
                                                 atWorldPoints:(NSData *)worldPoints
                                                     tolerance:(double)tolerance
                                                includeTangent:(BOOL)includeTangent
                                                        status:(nullable OCCTOpStatus *)status {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || shape->_shape.IsNull()) return nil;
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) {
        M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"no face was picked");
        return nil;
    }
    const double *pts = (const double *)worldPoints.bytes;
    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopoDS_Shape &input = M3DCachedInputSolid(shape);
        const TopTools_IndexedMapOfShape &faceMap = M3DCachedFaceMap(shape);
        std::set<Standard_Integer> picked = M3DNearestFaces(faceMap, pts, count, tolerance);
        if (picked.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"no face within tolerance of the pick");
            return nil;
        }
        const TopoDS_Face pickedFace = picked.size() == 1
            ? TopoDS::Face(faceMap(*picked.begin())) : TopoDS_Face();
        if (includeTangent) {
            picked = M3DTangentChain(input, faceMap, picked, &M3DCachedInputEdgeFaces(shape));
        }
        TopTools_ListOfShape faces;
        for (Standard_Integer i : picked) faces.Append(faceMap(i));
        const double beforeVolume = M3DCachedSingleSolidVolume(shape);
#if DEBUG
        gM3DDebugDragPlanBuilds.fetch_add(1, std::memory_order_relaxed);
#endif
        OCCTOffsetFacePlan *plan = [OCCTOffsetFacePlan new];
        plan->_shape = shape;
        plan->_input = input;
        plan->_picked = std::move(picked);
        plan->_pickedFace = pickedFace;
        plan->_faces = faces;
        plan->_beforeVolume = beforeVolume;
        plan->_tolerance = tolerance;
        plan->_includeTangent = includeTangent;
        M3DSetStatus(status, OCCTOpCodeOK, nil);
        return plan;
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (nullable OCCTShape *)offsetFacesWithPlan:(OCCTOffsetFacePlan *)plan
                                   distance:(double)distance
                            deadlineSeconds:(double)deadlineSeconds
                                     status:(nullable OCCTOpStatus *)status
                                    history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (plan == nil || plan->_shape == nil) return nil;
    return M3DOffsetFacesPrepared(
        plan->_shape, plan->_input, M3DCachedFaceMap(plan->_shape),
        M3DCachedInputEdgeFaces(plan->_shape), plan->_picked, plan->_pickedFace,
        plan->_faces, plan->_beforeVolume, distance, plan->_tolerance,
        plan->_includeTangent, deadlineSeconds, status, history);
}

+ (nullable OCCTShape *)offsetFacesOfShape:(OCCTShape *)shape
                             atWorldPoints:(NSData *)worldPoints
                                  distance:(double)distance
                                 tolerance:(double)tolerance
                            includeTangent:(BOOL)includeTangent
                           deadlineSeconds:(double)deadlineSeconds
                                    status:(nullable OCCTOpStatus *)status
                                   history:(nullable OCCTShapeHistory *)history {
    M3DSetStatus(status, OCCTOpCodeKernelRefused, @"no input");
    if (shape == nil || shape->_shape.IsNull()) return nil;
    if (!std::isfinite(distance) || fabs(distance) < 1e-7) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"the offset distance is zero");
        return nil;
    }
    const NSUInteger count = worldPoints.length / (3 * sizeof(double));
    if (count == 0) {
        M3DSetStatus(status, OCCTOpCodeNoTargetMatched, @"no face was picked");
        return nil;
    }
    const double *pts = (const double *)worldPoints.bytes;

    try {
        if (!M3DCachedFiniteBounds(shape)) {
            M3DSetStatus(status, OCCTOpCodeKernelRefused,
                          @"the body has empty or non-finite geometry");
            return nil;
        }
        const TopoDS_Shape &input = M3DCachedInputSolid(shape);
        const TopTools_IndexedMapOfShape &faceMap = M3DCachedFaceMap(shape);
        std::set<Standard_Integer> picked = M3DNearestFaces(faceMap, pts, count, tolerance);
        if (picked.empty()) {
            M3DSetStatus(status, OCCTOpCodeNoTargetMatched,
                          @"no face within tolerance of the pick");
            return nil;
        }
        const TopoDS_Face pickedFace = picked.size() == 1
            ? TopoDS::Face(faceMap(*picked.begin())) : TopoDS_Face();
        const TopTools_IndexedDataMapOfShapeListOfShape &inputEdgeFaces =
            M3DCachedInputEdgeFaces(shape);
        if (includeTangent) picked = M3DTangentChain(input, faceMap, picked, &inputEdgeFaces);
        TopTools_ListOfShape faces;
        for (Standard_Integer i : picked) faces.Append(faceMap(i));
        const double before = M3DCachedSingleSolidVolume(shape);
        return M3DOffsetFacesPrepared(
            shape, input, faceMap, inputEdgeFaces, picked, pickedFace, faces,
            before, distance, tolerance, includeTangent, deadlineSeconds, status, history);
    } catch (Standard_Failure &e) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused,
                      [NSString stringWithFormat:@"%s", e.GetMessageString()]);
        return nil;
    } catch (...) {
        M3DSetStatus(status, OCCTOpCodeKernelRefused, @"kernel exception");
        return nil;
    }
}

+ (double)volumeOfShape:(OCCTShape *)shape {
    return M3DCachedVolume(shape);
}

+ (BOOL)boundsOfShape:(OCCTShape *)shape min:(double *)outMin max:(double *)outMax {
    if (outMin == nullptr || outMax == nullptr) return NO;
    return M3DCachedBounds(shape, outMin, outMax) ? YES : NO;
}

+ (double)maxToleranceOfShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return 0.0;
    try {
        ShapeAnalysis_ShapeTolerance analysis;
        // mode > 0 = the MAXIMAL tolerance any sub-shape carries.
        return analysis.Tolerance(shape->_shape, 1);
    } catch (...) {
        return 0.0;
    }
}


@end

void M3DFaceMeshClearAll() {
    std::lock_guard<std::mutex> lock(gM3DFaceMeshMutex);
    M3DFaceMeshClearLocked();
}

void M3DFaceMeshGetLastStats(long *hits, long *misses) {
    std::lock_guard<std::mutex> lock(gM3DFaceMeshMutex);
    if (hits) *hits = gM3DFaceMeshLastHits;
    if (misses) *misses = gM3DFaceMeshLastMisses;
}
