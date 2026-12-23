//
//  OCCTBridge+Loft.mm
//  modlr3d
//
//  The designed loft's solid, assembled from the B-spline wall surfaces its
//  layout computed (no ThruSections: the surfaces are decided in Swift so
//  the preview mesh samples exactly the same ones), plus the boundary of a
//  planar face used as a loft section.
//

#import "OCCTBridgeInternal.h"

#include <BRepBuilderAPI_MakeFace.hxx>
#include <BRepBuilderAPI_Sewing.hxx>
#include <BRepBuilderAPI_MakeSolid.hxx>
#include <BRepLib.hxx>
#include <BRepLProp_SLProps.hxx>
#include <BRepAdaptor_Surface.hxx>
#include <BRepAdaptor_Curve.hxx>
#include <BRepTools_WireExplorer.hxx>
#include <Geom_BSplineSurface.hxx>
#include <Geom_BSplineCurve.hxx>
#include <Geom_Plane.hxx>
#include <Geom_Circle.hxx>
#include <GeomConvert_BSplineCurveToBezierCurve.hxx>
#include <Geom_BezierCurve.hxx>
#include <Geom_Line.hxx>
#include <Geom_TrimmedCurve.hxx>
#include <Geom2d_Curve.hxx>
#include <ShapeFix_Face.hxx>
#include <ShapeFix_Solid.hxx>
#include <ShapeFix_Wire.hxx>
#include <TColgp_Array1OfPnt.hxx>
#include <TColgp_Array2OfPnt.hxx>
#include <TColStd_Array1OfReal.hxx>
#include <TColStd_Array1OfInteger.hxx>
#include <TColStd_Array2OfReal.hxx>
#include <TopTools_IndexedDataMapOfShapeListOfShape.hxx>
#include <TopoDS_Shell.hxx>

namespace {

/// Distinct knots and multiplicities of a full knot vector.
void M3DCompressKnots(const std::vector<double> &full, std::vector<double> &knots, std::vector<int> &mults) {
    for (double k : full) {
        if (!knots.empty() && std::fabs(k - knots.back()) <= 1e-12 * std::max(1.0, std::fabs(k))) {
            mults.back() += 1;
        } else {
            knots.push_back(k);
            mults.push_back(1);
        }
    }
}

/// Bézier chain knots: breaks with multiplicity `degree`, ends `degree + 1`.
void M3DChainKnots(const double *breaks, int count, int degree,
                   TColStd_Array1OfReal &knots, TColStd_Array1OfInteger &mults) {
    for (int i = 0; i < count; ++i) {
        knots.SetValue(i + 1, breaks[i]);
        mults.SetValue(i + 1, (i == 0 || i == count - 1) ? degree + 1 : degree);
    }
}

bool M3DHasRationalWeights(const double *poles, int count) {
    for (int i = 0; i < count; ++i) {
        if (std::fabs(poles[4 * i + 3] - 1.0) > 1e-12) return true;
    }
    return false;
}

Handle(Geom_BSplineSurface) M3DWallSurface(NSData *data) {
    const double *p = (const double *)data.bytes;
    const NSUInteger total = data.length / sizeof(double);
    if (total < 6) return nullptr;
    const int uDeg = (int)p[0], vDeg = (int)p[1], nBreaks = (int)p[2], nVKnots = (int)p[3];
    const int nU = (int)p[4], nV = (int)p[5];
    if (uDeg < 1 || vDeg < 1 || nBreaks < 2 || nU < 2 || nV < 2) return nullptr;
    if (total < (NSUInteger)(6 + nBreaks + nVKnots + 4 * nU * nV)) return nullptr;
    const double *breaks = p + 6;
    const double *vFull = breaks + nBreaks;
    const double *poles = vFull + nVKnots;
    TColStd_Array1OfReal uKnots(1, nBreaks);
    TColStd_Array1OfInteger uMults(1, nBreaks);
    M3DChainKnots(breaks, nBreaks, uDeg, uKnots, uMults);
    std::vector<double> vk; std::vector<int> vm;
    M3DCompressKnots(std::vector<double>(vFull, vFull + nVKnots), vk, vm);
    TColStd_Array1OfReal vKnots(1, (int)vk.size());
    TColStd_Array1OfInteger vMults(1, (int)vk.size());
    for (size_t i = 0; i < vk.size(); ++i) {
        vKnots.SetValue((int)i + 1, vk[i]);
        vMults.SetValue((int)i + 1, vm[i]);
    }
    TColgp_Array2OfPnt pts(1, nU, 1, nV);
    TColStd_Array2OfReal weights(1, nU, 1, nV);
    for (int j = 0; j < nV; ++j) {
        for (int i = 0; i < nU; ++i) {
            const double *h = poles + 4 * (j * nU + i);
            if (!(h[3] > 0)) return nullptr;
            pts.SetValue(i + 1, j + 1, gp_Pnt(h[0] / h[3], h[1] / h[3], h[2] / h[3]));
            weights.SetValue(i + 1, j + 1, h[3]);
        }
    }
    if (M3DHasRationalWeights(poles, nU * nV)) {
        return new Geom_BSplineSurface(pts, weights, uKnots, vKnots, uMults, vMults, uDeg, vDeg);
    }
    return new Geom_BSplineSurface(pts, uKnots, vKnots, uMults, vMults, uDeg, vDeg);
}

/// One cap loop's curve: reads from `p`, advances it.
Handle(Geom_BSplineCurve) M3DCapCurve(const double *&p, const double *end) {
    if (p + 2 > end) return nullptr;
    const int degree = (int)p[0], nBreaks = (int)p[1];
    p += 2;
    if (degree < 1 || nBreaks < 2 || p + nBreaks + 1 > end) return nullptr;
    const double *breaks = p;
    p += nBreaks;
    const int nPoles = (int)p[0];
    p += 1;
    if (nPoles != (nBreaks - 1) * degree + 1 || p + 4 * nPoles > end) return nullptr;
    TColStd_Array1OfReal knots(1, nBreaks);
    TColStd_Array1OfInteger mults(1, nBreaks);
    M3DChainKnots(breaks, nBreaks, degree, knots, mults);
    TColgp_Array1OfPnt pts(1, nPoles);
    TColStd_Array1OfReal weights(1, nPoles);
    for (int i = 0; i < nPoles; ++i) {
        const double *h = p + 4 * i;
        if (!(h[3] > 0)) return nullptr;
        pts.SetValue(i + 1, gp_Pnt(h[0] / h[3], h[1] / h[3], h[2] / h[3]));
        weights.SetValue(i + 1, h[3]);
    }
    const bool rational = M3DHasRationalWeights(p, nPoles);
    p += 4 * nPoles;
    if (rational) return new Geom_BSplineCurve(pts, weights, knots, mults, degree);
    return new Geom_BSplineCurve(pts, knots, mults, degree);
}

TopoDS_Face M3DCapFace(NSData *data, double tolerance) {
    const double *p = (const double *)data.bytes;
    const double *end = p + data.length / sizeof(double);
    if (p + 7 > end) return TopoDS_Face();
    const gp_Dir normal(p[0], p[1], p[2]);
    const gp_Pnt origin(p[3], p[4], p[5]);
    const int loops = (int)p[6];
    p += 7;
    gp_Pln plane(origin, normal);
    TopoDS_Face face;
    for (int l = 0; l < loops; ++l) {
        if (p + 1 > end) return TopoDS_Face();
        const int curves = (int)p[0];
        p += 1;
        BRepBuilderAPI_MakeWire mw;
        for (int c = 0; c < curves; ++c) {
            Handle(Geom_BSplineCurve) curve = M3DCapCurve(p, end);
            if (curve.IsNull()) return TopoDS_Face();
            BRepBuilderAPI_MakeEdge me(curve);
            if (!me.IsDone()) return TopoDS_Face();
            mw.Add(me.Edge());
            if (!mw.IsDone()) return TopoDS_Face();
        }
        TopoDS_Wire wire = mw.Wire();
        if (l == 0) {
            BRepBuilderAPI_MakeFace mf(plane, wire, Standard_True);
            if (!mf.IsDone()) return TopoDS_Face();
            face = mf.Face();
        } else {
            BRepBuilderAPI_MakeFace mf(face);
            mf.Add(wire);
            if (!mf.IsDone()) return TopoDS_Face();
            face = mf.Face();
        }
    }
    ShapeFix_Face fix(face);
    fix.SetPrecision(tolerance);
    fix.FixOrientationMode() = 1;
    fix.Perform();
    return fix.Face();
}

/// An edge's exact curve as Bézier spans in wire order, appended to `out`:
/// the span count, then per span its degree and poles (x y z weight). A
/// count of 0 when it has none.
void M3DAppendBezierSpans(const TopoDS_Edge &edge, bool reversed, std::vector<double> &out) {
    std::vector<double> spans;
    int count = 0;
    try {
        double f = 0, l = 0;
        Handle(Geom_Curve) curve = BRep_Tool::Curve(edge, f, l);
        if (!curve.IsNull()) {
            Handle(Geom_BSplineCurve) spline =
                GeomConvert::CurveToBSplineCurve(new Geom_TrimmedCurve(curve, f, l));
            if (!spline.IsNull()) {
                GeomConvert_BSplineCurveToBezierCurve split(spline);
                count = split.NbArcs();
                for (int a = 1; a <= count; ++a) {
                    Handle(Geom_BezierCurve) arc = split.Arc(reversed ? count + 1 - a : a);
                    if (reversed) arc->Reverse();
                    spans.push_back((double)arc->Degree());
                    for (int i = 1; i <= arc->NbPoles(); ++i) {
                        const gp_Pnt q = arc->Pole(i);
                        spans.insert(spans.end(), {q.X(), q.Y(), q.Z(), arc->Weight(i)});
                    }
                }
            }
        }
    } catch (...) {
        count = 0;
    }
    out.push_back((double)count);
    if (count > 0) out.insert(out.end(), spans.begin(), spans.end());
}

} // namespace

@implementation OCCTBridge (Loft)

+ (nullable OCCTShape *)loftShapeWithWalls:(NSArray<NSData *> *)walls
                                      caps:(NSArray<NSData *> *)caps
                                 tolerance:(double)tolerance
                               faceIndices:(NSData * _Nullable * _Nullable)faceIndices {
    if (walls.count == 0) return nil;
    try {
        std::vector<TopoDS_Face> faces;
        for (NSData *wall in walls) {
            Handle(Geom_BSplineSurface) surface = M3DWallSurface(wall);
            if (surface.IsNull()) return nil;
            Standard_Real u0, u1, v0, v1;
            surface->Bounds(u0, u1, v0, v1);
            BRepBuilderAPI_MakeFace mf(surface, u0, u1, v0, v1, tolerance);
            if (!mf.IsDone()) return nil;
            faces.push_back(mf.Face());
        }
        for (NSData *cap in caps) {
            TopoDS_Face face = M3DCapFace(cap, tolerance);
            if (face.IsNull()) return nil;
            faces.push_back(face);
        }
        BRepBuilderAPI_Sewing sewing(tolerance);
        for (const TopoDS_Face &face : faces) sewing.Add(face);
        sewing.Perform();
        const TopoDS_Shape sewn = sewing.SewedShape();
        if (sewn.IsNull()) return nil;
        TopoDS_Shell shell;
        int shells = 0;
        for (TopExp_Explorer ex(sewn, TopAbs_SHELL); ex.More(); ex.Next()) {
            shell = TopoDS::Shell(ex.Current());
            ++shells;
        }
        if (shells == 0 && sewn.ShapeType() == TopAbs_FACE) {
            // One face closed both ways (a ring of a single column).
            BRep_Builder builder;
            builder.MakeShell(shell);
            builder.Add(shell, sewn);
            shell.Closed(Standard_True);
            shells = 1;
        }
        if (shells != 1) return nil;
        if (sewing.NbFreeEdges() > 0) return nil;
        BRepBuilderAPI_MakeSolid ms(shell);
        if (!ms.IsDone()) return nil;
        TopoDS_Solid solid = ms.Solid();
        BRepLib::OrientClosedSolid(solid);
        TopTools_IndexedMapOfShape finalFaces;
        TopExp::MapShapes(solid, TopAbs_FACE, finalFaces);
        if (faceIndices != nullptr) {
            std::vector<int32_t> indices;
            for (const TopoDS_Face &face : faces) {
                TopoDS_Shape now = sewing.IsModified(face) ? sewing.Modified(face) : face;
                int32_t index = 0;
                if (!now.IsNull()) {
                    if (now.ShapeType() == TopAbs_FACE) {
                        index = (int32_t)finalFaces.FindIndex(now);
                    } else {
                        TopExp_Explorer ex(now, TopAbs_FACE);
                        if (ex.More()) index = (int32_t)finalFaces.FindIndex(ex.Current());
                    }
                }
                indices.push_back(index);
            }
            *faceIndices = [NSData dataWithBytes:indices.data() length:indices.size() * sizeof(int32_t)];
        }
        OCCTShape *out = [OCCTShape new];
        out->_shape = solid;
        return out;
    } catch (...) {
        return nil;
    }
}

+ (nullable NSData *)loftFaceBoundaryOfShape:(OCCTShape *)shape
                                   faceIndex:(NSInteger)faceIndex {
    if (shape == nil || faceIndex < 1) return nil;
    try {
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
        if (faceIndex > faceMap.Extent()) return nil;
        const TopoDS_Face face = TopoDS::Face(faceMap.FindKey((Standard_Integer)faceIndex));
        Handle(Geom_Plane) plane = Handle(Geom_Plane)::DownCast(BRep_Tool::Surface(face));
        if (plane.IsNull()) return nil;
        gp_Ax3 ax = plane->Position();
        gp_Dir normal = ax.Direction();
        if (face.Orientation() == TopAbs_REVERSED) normal.Reverse();
        const gp_Pnt origin = ax.Location();
        const gp_Dir xAxis = ax.XDirection();

        TopTools_IndexedDataMapOfShapeListOfShape edgeFaces;
        TopExp::MapShapesAndAncestors(shape->_shape, TopAbs_EDGE, TopAbs_FACE, edgeFaces);

        std::vector<double> out = {normal.X(), normal.Y(), normal.Z(), origin.X(), origin.Y(), origin.Z(),
                                   xAxis.X(), xAxis.Y(), xAxis.Z()};
        const TopoDS_Wire outer = BRepTools::OuterWire(face);
        std::vector<TopoDS_Wire> wires;
        if (!outer.IsNull()) wires.push_back(outer);
        for (TopExp_Explorer ex(face, TopAbs_WIRE); ex.More(); ex.Next()) {
            if (!ex.Current().IsSame(outer)) wires.push_back(TopoDS::Wire(ex.Current()));
        }
        out.push_back((double)wires.size());
        const int samples = 17;
        for (const TopoDS_Wire &wire : wires) {
            std::vector<TopoDS_Edge> edges;
            for (BRepTools_WireExplorer we(wire, face); we.More(); we.Next()) edges.push_back(we.Current());
            out.push_back((double)edges.size());
            for (const TopoDS_Edge &edge : edges) {
                BRepAdaptor_Curve curve(edge);
                double f = curve.FirstParameter(), l = curve.LastParameter();
                const bool reversed = edge.Orientation() == TopAbs_REVERSED;
                auto at = [&](double s) { return reversed ? l - (l - f) * s : f + (l - f) * s; };
                const GeomAbs_CurveType type = curve.GetType();
                const bool closed = BRep_Tool::IsClosed(edge) || curve.Value(f).Distance(curve.Value(l)) < 1e-9;
                if (type == GeomAbs_Line) {
                    out.push_back(0); out.push_back(2);
                    for (double s : {0.0, 1.0}) { gp_Pnt q = curve.Value(at(s)); out.insert(out.end(), {q.X(), q.Y(), q.Z()}); }
                } else if (type == GeomAbs_Circle && closed) {
                    const gp_Circ circ = curve.Circle();
                    out.push_back(2); out.push_back(3);
                    const gp_Pnt c = circ.Location(), q = curve.Value(at(0));
                    out.insert(out.end(), {c.X(), c.Y(), c.Z(), q.X(), q.Y(), q.Z(), circ.Radius(), 0, 0});
                } else if (type == GeomAbs_Circle) {
                    out.push_back(1); out.push_back(3);
                    for (double s : {0.0, 0.5, 1.0}) { gp_Pnt q = curve.Value(at(s)); out.insert(out.end(), {q.X(), q.Y(), q.Z()}); }
                } else {
                    const int n = 24;
                    out.push_back(3); out.push_back(n + 1);
                    for (int k = 0; k <= n; ++k) { gp_Pnt q = curve.Value(at((double)k / n)); out.insert(out.end(), {q.X(), q.Y(), q.Z()}); }
                    M3DAppendBezierSpans(edge, reversed, out);
                }
                // The face on the other side of this edge.
                TopoDS_Face neighbour;
                if (edgeFaces.Contains(edge)) {
                    for (TopTools_ListIteratorOfListOfShape it(edgeFaces.FindFromKey(edge)); it.More(); it.Next()) {
                        if (!it.Value().IsSame(face)) { neighbour = TopoDS::Face(it.Value()); break; }
                    }
                }
                Handle(Geom2d_Curve) pcurve;
                double pf = 0, pl = 0;
                if (!neighbour.IsNull()) pcurve = BRep_Tool::CurveOnSurface(edge, neighbour, pf, pl);
                BRepAdaptor_Surface nsurf;
                if (!neighbour.IsNull()) nsurf.Initialize(neighbour);
                out.push_back(samples);
                for (int k = 0; k < samples; ++k) {
                    const double s = (double)k / (samples - 1);
                    const double t = at(s);
                    gp_Pnt q; gp_Vec d;
                    curve.D1(t, q, d);
                    gp_Vec m(0, 0, 0);
                    if (!pcurve.IsNull()) {
                        const gp_Pnt2d uv = pcurve->Value(t);
                        gp_Pnt sp; gp_Vec su, sv;
                        nsurf.D1(uv.X(), uv.Y(), sp, su, sv);
                        m = su.Crossed(sv);
                        if (m.Magnitude() > 1e-15) m.Normalize(); else m = gp_Vec(0, 0, 0);
                    }
                    out.insert(out.end(), {q.X(), q.Y(), q.Z(), d.X(), d.Y(), d.Z(), m.X(), m.Y(), m.Z()});
                }
            }
        }
        return [NSData dataWithBytes:out.data() length:out.size() * sizeof(double)];
    } catch (...) {
        return nil;
    }
}

@end
