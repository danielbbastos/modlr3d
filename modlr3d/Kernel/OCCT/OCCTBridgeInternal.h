//
//  OCCTBridgeInternal.h
//  modlr3d
//
//  Internal C++ / Obj-C++ declarations shared across OCCTBridge*.mm translation
//  units. NEVER import this header from Swift or modlr3d-Bridging-Header.h.
//

#pragma once

// OCCT was built with OCC_CONVERT_SIGNALS (its handler machinery is in the
// archive); defining it here makes OCC_CATCH_SIGNALS expand to the matching
// setjmp point, so a hardware fault inside the kernel becomes a C++
// exception instead of taking the app down. See "Crash guard" below.
#define OCC_CONVERT_SIGNALS 1
#import "OCCTBridge.h"

#include <vector>
#include <mutex>
#include <chrono>
#include <atomic>
#include <list>
#include <unordered_map>
#include <algorithm>
#include <csignal>
#include <memory>
#include <OSD.hxx>
#include <Standard_ErrorHandler.hxx>
#include <Standard_Failure.hxx>
#include <limits>
#include <set>
#include <cmath>
#include <Bnd_Box.hxx>
#include <BRepBndLib.hxx>
#include <cstdint>
#include <cstring>
#include <sstream>
#include <string>

#include <BRepTools.hxx>
#include <BRepTools_CopyModification.hxx>
#include <BRepTools_Modifier.hxx>
#include <BRepGProp_Face.hxx>
#include <BRep_Builder.hxx>
#include <BRepClass3d_SolidClassifier.hxx>
#include <BRepFilletAPI_MakeFillet.hxx>
#include <BlendFunc_ConstRad.hxx>
#include <BRepAlgoAPI_Defeaturing.hxx>
#include <BRepAlgoAPI_Splitter.hxx>
#include <ShapeUpgrade_UnifySameDomain.hxx>
#include <TopTools_ListOfShape.hxx>
#include <BRepFilletAPI_MakeChamfer.hxx>
#include <BRepFilletAPI_LocalOperation.hxx>
#include <STEPControl_Writer.hxx>
#include <STEPControl_Reader.hxx>
#include <STEPCAFControl_Writer.hxx>
#include <STEPCAFControl_Reader.hxx>
#include <TDF_LabelSequence.hxx>
#include <BRepClass_FaceClassifier.hxx>
#include <NCollection_DataMap.hxx>
#include <TopTools_ShapeMapHasher.hxx>
#include <array>
#include <TDocStd_Document.hxx>
#include <XCAFDoc_DocumentTool.hxx>
#include <XCAFDoc_ShapeTool.hxx>
#include <XCAFDoc_ColorTool.hxx>
#include <TDataStd_Name.hxx>
#include <TDF_Label.hxx>
#include <TCollection_ExtendedString.hxx>
#include <Quantity_ColorRGBA.hxx>
#include <IGESControl_Writer.hxx>
#include <IGESControl_Reader.hxx>
#include <IGESControl_Controller.hxx>
#include <BRepBuilderAPI_Sewing.hxx>
#include <BRepBuilderAPI_MakeSolid.hxx>
#include <IFSelect_ReturnStatus.hxx>
#include <BRepOffsetAPI_MakeThickSolid.hxx>
#include <ShapeUpgrade_ShapeDivideContinuity.hxx>
#include <ShapeBuild_ReShape.hxx>
#include <BRepTools_History.hxx>
#include <BRepOffsetAPI_DraftAngle.hxx>
#include <BRepOffsetAPI_MakeOffsetShape.hxx>
#include <BRepOffset_MakeOffset.hxx>
#include <BRepFeat_MakePrism.hxx>
#include <BRepAdaptor_Curve2d.hxx>
#include <TopTools_IndexedDataMapOfShapeListOfShape.hxx>
#include <BRepAdaptor_Curve.hxx>
#include <BRepAlgoAPI_Section.hxx>
#include <GCPnts_UniformDeflection.hxx>
#include <GCPnts_AbscissaPoint.hxx>
#include <gp_Pln.hxx>
#include <Geom_Surface.hxx>
#include <Geom_OffsetSurface.hxx>
#include <GeomLProp_SLProps.hxx>
#include <Geom_BSplineSurface.hxx>
#include <Geom_SurfaceOfLinearExtrusion.hxx>
#include <Geom_SurfaceOfRevolution.hxx>
#include <Geom_RectangularTrimmedSurface.hxx>
#include <Geom2d_Curve.hxx>
#include <GeomAPI_ProjectPointOnCurve.hxx>
#include <GeomAPI_ProjectPointOnSurf.hxx>
#include <Geom_Curve.hxx>
#include <TopExp.hxx>
#include <TopTools_IndexedMapOfShape.hxx>

#include <Standard_Version.hxx>

#include <BRepPrimAPI_MakeBox.hxx>
#include <BRepPrimAPI_MakePrism.hxx>
#include <BRepPrimAPI_MakeRevol.hxx>
#include <BRepOffsetAPI_ThruSections.hxx>
#include <BRepFill.hxx>
#include <BRepFill_Filling.hxx>
#include <BRepOffsetAPI_MakePipe.hxx>
#include <BRepOffsetAPI_MakePipeShell.hxx>
#include <TopTools_DataMapOfShapeShape.hxx>
#include <Geom_CylindricalSurface.hxx>
#include <Geom2d_Line.hxx>
#include <BRepLib.hxx>
#include <BRepTools_WireExplorer.hxx>
#include <gp_Ax3.hxx>
#include <BRepBuilderAPI_TransitionMode.hxx>
#include <BRepBuilderAPI_MakePolygon.hxx>
#include <BRepPrimAPI_MakeCylinder.hxx>
#include <BRepPrimAPI_MakeSphere.hxx>
#include <BRepAdaptor_Surface.hxx>
#include <Poly_Triangle.hxx>
#include <TopAbs_Orientation.hxx>
#include <gp_Pnt2d.hxx>
#include <BRepBuilderAPI_MakeEdge.hxx>
#include <BRepBuilderAPI_MakeWire.hxx>
#include <BRepBuilderAPI_MakeFace.hxx>
#include <BRepMesh_IncrementalMesh.hxx>
#include <IMeshTools_Parameters.hxx>
#include <BRepGProp.hxx>
#include <GProp_GProps.hxx>
#include <BRep_Tool.hxx>
#include <BRepAdaptor_Surface.hxx>
#include <GeomAbs_SurfaceType.hxx>
#include <Poly_Triangulation.hxx>
#include <Poly_Polygon3D.hxx>
#include <Poly_PolygonOnTriangulation.hxx>
#include <TopExp_Explorer.hxx>
#include <TopLoc_Location.hxx>
#include <TopoDS.hxx>
#include <TopoDS_Edge.hxx>
#include <TopoDS_Wire.hxx>
#include <TopoDS_Face.hxx>
#include <TopoDS_Shape.hxx>
#include <gp_Ax2.hxx>
#include <gp_Circ.hxx>
#include <gp_Elips.hxx>
#include <GC_MakeArcOfCircle.hxx>
#include <Geom_BSplineCurve.hxx>
#include <GeomConvert.hxx>
#include <TColGeom_HArray1OfBSplineCurve.hxx>
#include <Geom_Plane.hxx>
#include <TColgp_Array1OfPnt.hxx>
#include <TColStd_Array1OfReal.hxx>
#include <TColStd_Array1OfInteger.hxx>
#include <gp_Pnt2d.hxx>
#include <algorithm>
#include <cmath>
#include <Geom_TrimmedCurve.hxx>
#include <gp_Dir.hxx>
#include <gp_Lin.hxx>
#include <gp_Cylinder.hxx>
#include <gp_Pnt.hxx>
#include <gp_Vec.hxx>
#include <gp_Trsf.hxx>
#include <BRepBuilderAPI_MakePolygon.hxx>
#include <BRepBuilderAPI_Transform.hxx>
#include <BRepBuilderAPI_GTransform.hxx>
#include <gp_GTrsf.hxx>
#include <BRepAlgoAPI_Fuse.hxx>
#include <BRepAlgoAPI_Cut.hxx>
#include <BRepAlgoAPI_Common.hxx>
#include <BRepAlgoAPI_BooleanOperation.hxx>
#include <BRepCheck_Analyzer.hxx>
#include <ShapeFix_Shape.hxx>
#include <ShapeAnalysis_ShapeTolerance.hxx>
#include <BRepExtrema_DistShapeShape.hxx>
#include <BRepBuilderAPI_MakeVertex.hxx>
#include <BRepBuilderAPI_MakeShape.hxx>
#include <Precision.hxx>
#include <Standard_Failure.hxx>
#include <GeomAbs_Shape.hxx>
#include <Message_ProgressIndicator.hxx>
#include <Message_ProgressScope.hxx>
#include <TopTools_FormatVersion.hxx>
#include <functional>
#include <map>
#include <array>
#include <BRepCheck_Result.hxx>
#include <BRepCheck_Status.hxx>
#include <NCollection_List.hxx>
#include <BOPAlgo_ArgumentAnalyzer.hxx>
#include <BOPAlgo_MakerVolume.hxx>
#include <BOPAlgo_CheckResult.hxx>
#include <BOPAlgo_ListOfCheckResult.hxx>
#include <BRepBuilderAPI_Copy.hxx>
#include <ShapeAnalysis_FreeBounds.hxx>
#include <TopTools_MapOfShape.hxx>
#include <TopTools_ListOfShape.hxx>
#include <TopoDS_Iterator.hxx>
#include <TopoDS_Compound.hxx>
#include <TopoDS_Shell.hxx>
#include <TopoDS_Solid.hxx>


// Lazy, thread-safe per-shape topology and property cache. `OCCTShape->_shape`
// is immutable after creation, so each `once_flag` populates once and readers
// share const references lock-free.
struct M3DShapeCache {
    std::once_flag finiteBoundsOnce;
    bool finiteBounds = false;

    std::once_flag boundsOnce;
    bool hasBounds = false;
    double boundsMin[3] = {0.0, 0.0, 0.0};
    double boundsMax[3] = {0.0, 0.0, 0.0};

    std::once_flag singleSolidOnce;
    TopoDS_Shape singleSolid;
    int solidCount = 0;

    std::once_flag volumeOnce;
    double volume = 0.0;

    std::once_flag singleSolidVolumeOnce;
    double singleSolidVolume = 0.0;

    std::once_flag faceMapOnce;
    TopTools_IndexedMapOfShape faceMap;

    std::once_flag edgeMapOnce;
    TopTools_IndexedMapOfShape edgeMap;

    std::once_flag edgeFacesOnce;
    TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;

    std::once_flag inputEdgeFacesOnce;
    TopTools_IndexedDataMapOfShapeListOfShape inputEdgeFaces;
};


// Opaque handle: a world-space solid. The C++ TopoDS_Shape ivar is destroyed
// automatically (ARC runs C++ ivar destructors in Obj-C++).
@interface OCCTShape () {
@public
    TopoDS_Shape _shape;
    std::atomic<bool> _knownValid;
    // Set only on an unchecked boolean preview whose same-domain merge was not
    // validated: the unmerged result, which `ensureValidShape:status:` falls
    // back to when the merged one fails, as the validated path does.
    TopoDS_Shape _unmergedFallback;
    // Set only on an unchecked result: the op's inputs, whose tolerances join
    // the pre-heal baseline in `ensureValidShape:status:` as they do on the
    // validated boolean path.
    std::vector<TopoDS_Shape> _toleranceInputs;
    std::unique_ptr<M3DShapeCache> _cache;
}
@end

@interface OCCTCancelToken () {
@public
    std::shared_ptr<std::atomic<bool>> _flag;
}
@end

@interface OCCTImportedPart () {
@public
    NSString *_name;
    NSArray<NSNumber *> *_color;
    NSData *_faces;
}
@end

@interface OCCTPlaneBasis () {
@public
    double _o[3], _x[3], _y[3], _n[3];
}
@end

extern thread_local std::shared_ptr<std::atomic<bool>> gM3DThreadCancelFlag;

static inline bool M3DIsThreadCancelled() {
    return gM3DThreadCancelFlag && gM3DThreadCancelFlag->load(std::memory_order_relaxed);
}

// can spin FOREVER on degenerate input — an infinite loop no catch(...)
// reaches, on the MainActor. Passed as `indicator->Start()` to any op that
// accepts a Message_ProgressRange; `Fired()` says the deadline tripped, so
// the caller returns a clean failure instead of trusting a half-built
// result. (FreeCAD wraps the same mechanism around its long ops —
// docs/FREECAD_PLAYBOOK.md H1.)
class M3DDeadlineProgress : public Message_ProgressIndicator {
public:
    explicit M3DDeadlineProgress(double seconds)
        : myDeadline(CFAbsoluteTimeGetCurrent() + seconds),
          myCancelFlag(gM3DThreadCancelFlag) {}
    Standard_Boolean UserBreak() Standard_OVERRIDE {
        return (myCancelFlag && myCancelFlag->load(std::memory_order_relaxed))
            || CFAbsoluteTimeGetCurrent() > myDeadline;
    }
    void Show(const Message_ProgressScope &, const Standard_Boolean) Standard_OVERRIDE {}
    bool Fired() const {
        return (myCancelFlag && myCancelFlag->load(std::memory_order_relaxed))
            || CFAbsoluteTimeGetCurrent() > myDeadline;
    }
private:
    double myDeadline;
    std::shared_ptr<std::atomic<bool>> myCancelFlag;
};


static const double kM3DKernelDeadlineSeconds = 5.0;
static const double kM3DOpDeadlineSeconds = 30.0;

enum M3DBoolPhase { kBPValidate, kBPBuild, kBPExtract, kBPCopyUnify, kBPValidateResult, kBPHistory, kBPCount };

// Shared internal helpers implemented in OCCTBridge.mm
bool M3DFiniteBounds(const TopoDS_Shape &shape);
bool M3DHasTriangulation(const TopoDS_Shape &shape);
TopoDS_Shape M3DWithoutMesh(const TopoDS_Shape &shape);
bool M3DIsValid(const TopoDS_Shape &shape);
TopoDS_Shape M3DHeal(const TopoDS_Shape &shape);
TopoDS_Shape M3DHealAndValidate(const TopoDS_Shape &result);
OCCTShape *M3DWrapValidShape(const TopoDS_Shape &shape);
double M3DVolume(const TopoDS_Shape &shape);
void M3DPreMeshTori(const TopoDS_Shape &solid,
                    const IMeshTools_Parameters &base,
                    const Message_ProgressRange &progress);
double M3DSpanExactArea(const TopoDS_Face &face);
OCCTRenderMesh *TessellateShape(const TopoDS_Shape &solid,
                                double linearDeflection,
                                double angularDeflection,
                                bool useCache = false,
                                double deadlineSeconds = kM3DKernelDeadlineSeconds);
void M3DFaceMeshClearAll();
void M3DFaceMeshGetLastStats(long *hits, long *misses);
bool M3DPlausibleSectionCounts(NSData *data);

// Shared atomic flags & counters
extern std::atomic<int> gM3DBooleanParallelMode;
extern std::atomic<bool> gM3DBooleanOBB;
extern std::atomic<bool> gM3DSkipPreviewValidation;
extern std::atomic<int64_t> gM3DValidationCallCount;
extern std::atomic<uint64_t> gM3DNearestEdgeIndexCalls;

#if DEBUG
extern std::atomic<bool> gM3DOffsetLocalPrismEnabled;
extern std::atomic<int64_t> gM3DOffsetLocalPrismHits;
extern std::atomic<bool> gM3DOffsetPreferLocalIntersection;
extern bool gM3DBooleanUnmergedFallback;
extern bool gM3DBooleanValidCache;
extern std::atomic<int64_t> gM3DDebugBoundsBuilds;
extern std::atomic<int64_t> gM3DDebugVolumeBuilds;
extern std::atomic<int64_t> gM3DDebugEdgeFacesBuilds;
extern std::atomic<int64_t> gM3DDebugDragPlanBuilds;
extern std::atomic<int64_t> gM3DBoolPhaseNanos[kBPCount];
extern std::atomic<int64_t> gM3DBoolInputValidations;
extern thread_local long gM3DLastTessellatedFaces;
#endif
