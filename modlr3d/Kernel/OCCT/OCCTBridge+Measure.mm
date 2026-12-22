//
//  OCCTBridge+Measure.mm
//  modlr3d
//
//  Extracted from OCCTBridge.mm: serialization, render mesh, and Measure geometry.
//

#import "OCCTBridgeInternal.h"

@implementation OCCTBridge (Measure)

+ (nullable NSData *)serializedShape:(OCCTShape *)shape {
    if (shape == nil) return nil;
    try {
        // No triangulation in the blob (the mesh is derived state, re-built
        // on load — persisting it bloated every save), and the format
        // version PINNED so stored documents don't silently change format
        // when the linked OCCT is upgraded (review R4-O5,
        // docs/FREECAD_PLAYBOOK.md P1).
        std::ostringstream os;
        BRepTools::Write(shape->_shape, os,
                         /*withTriangles*/ Standard_False,
                         /*withNormals*/ Standard_False,
                         TopTools_FormatVersion_VERSION_2);
        const std::string s = os.str();
        if (s.empty()) return nil;
        return [NSData dataWithBytes:s.data() length:s.size()];
    } catch (...) {
        return nil;
    }
}

+ (nullable OCCTShape *)shapeFromSerialized:(NSData *)data {
    if (data.length == 0) return nil;
    // See M3DPlausibleSectionCounts: inflated declared counts hang OCCT's
    // reader in loops the deadline cannot interrupt.
    if (!M3DPlausibleSectionCounts(data)) return nil;
    try {
        std::istringstream is(std::string((const char *)data.bytes, data.length));
        TopoDS_Shape shape;
        BRep_Builder builder;
        // A stored blob is a TRUST BOUNDARY (docs/FREECAD_PLAYBOOK.md H1):
        // fuzzing proved a few flipped bytes can parse into a shape that
        // hangs the mesher or quietly carries invalid topology into every
        // downstream op. Deadline the read, then gate on finite bounds and
        // validity (with one heal attempt). A refused blob degrades to the
        // persisted render mesh — the documented fallback — not a crash.
        M3DDeadlineProgress *deadline =
            new M3DDeadlineProgress(kM3DKernelDeadlineSeconds);
        Handle(Message_ProgressIndicator) progress(deadline);
        BRepTools::Read(shape, is, builder, progress->Start());
        if (deadline->Fired() || shape.IsNull()) return nil;
        if (!M3DFiniteBounds(shape)) return nil;
        const TopoDS_Shape valid = M3DHealAndValidate(shape);
        if (valid.IsNull()) return nil;
        return M3DWrapValidShape(valid);
    } catch (...) {
        return nil;
    }
}

+ (OCCTRenderMesh *)renderMeshFromShape:(OCCTShape *)shape
                       angularDeflection:(double)angularDeflection
                        linearDeflection:(double)linearDeflection {
    return TessellateShape(shape->_shape, linearDeflection, angularDeflection, /*useCache*/ true);
}

#if DEBUG
+ (OCCTRenderMesh *)renderMeshFromShape:(OCCTShape *)shape
                       angularDeflection:(double)angularDeflection
                        linearDeflection:(double)linearDeflection
                         deadlineSeconds:(double)deadlineSeconds {
    return TessellateShape(shape->_shape, linearDeflection, angularDeflection, /*useCache*/ true,
                           deadlineSeconds);
}
#endif


// MARK: - Measure

/// The piece a Measure call names: the whole shape (0), face (1) or edge (2)
/// `index` in the shared 1-based indexed-map order. Null when it is missing.
static TopoDS_Shape M3DMeasurePiece(const TopoDS_Shape &shape, NSInteger kind, NSInteger index) {
    if (shape.IsNull()) return TopoDS_Shape();
    if (kind == 0) return shape;
    TopTools_IndexedMapOfShape map;
    TopExp::MapShapes(shape, kind == 1 ? TopAbs_FACE : TopAbs_EDGE, map);
    if (index < 1 || index > map.Extent()) return TopoDS_Shape();
    return map((Standard_Integer)index);
}

static void M3DPut(double *row, int at, const gp_XYZ &v) {
    row[at] = v.X(); row[at + 1] = v.Y(); row[at + 2] = v.Z();
}

+ (nullable NSData *)measureGeometryOfShape:(OCCTShape *)shape
                                       kind:(NSInteger)kind
                                      index:(NSInteger)index {
    if (shape == nil) return nil;
    try {
        const TopoDS_Shape piece = M3DMeasurePiece(shape->_shape, kind, index);
        if (piece.IsNull()) return nil;
        double row[20] = {0};
        row[0] = (double)kind;
        if (kind == 0) {
            // The volume from the Gauss–Kronrod rule (as `volumeOfShape`);
            // the centre of gravity from the classic adaptive rule. GK's
            // centre is off on seamed curved faces: a ring at x = 20 came
            // back centred at x = 23.5 with its volume exact.
            GProp_GProps gk;
            BRepGProp::VolumePropertiesGK(piece, gk, 1e-7, Standard_False, Standard_True);
            GProp_GProps classic;
            BRepGProp::VolumeProperties(piece, classic, 1e-7, Standard_False);
            row[1] = gk.Mass();
            M3DPut(row, 2, classic.CentreOfMass().XYZ());
        } else if (kind == 1) {
            const TopoDS_Face face = TopoDS::Face(piece);
            BRepAdaptor_Surface surf(face);
            GProp_GProps props;
            const bool planar = surf.GetType() == GeomAbs_Plane;
            if (planar) {
                BRepGProp::SurfaceProperties(face, props, 1e-7);
            } else {
                BRepGProp::SurfaceProperties(face, props);
            }
            double area = props.Mass();
            if (!planar) {
                const double exact = M3DSpanExactArea(face);
                if (exact > 0.0) area = exact;
            }
            row[2] = area;
            M3DPut(row, 3, props.CentreOfMass().XYZ());
            // A point ON the face, nearest its centroid: an annulus's
            // centroid sits in its hole, and a pin finds the face again by
            // the point it stored.
            {
                const TopoDS_Shape centre = BRepBuilderAPI_MakeVertex(props.CentreOfMass()).Shape();
                BRepExtrema_DistShapeShape onFace(centre, face);
                if (onFace.IsDone() && onFace.NbSolution() > 0) {
                    M3DPut(row, 14, onFace.PointOnShape2(1).XYZ());
                } else {
                    M3DPut(row, 14, props.CentreOfMass().XYZ());
                }
            }
            switch (surf.GetType()) {
                case GeomAbs_Plane: {
                    row[1] = 0;
                    // Outward, from the face's own parametrisation (see faceInfo).
                    Standard_Real u0 = 0, u1 = 0, v0 = 0, v1 = 0;
                    BRepTools::UVBounds(face, u0, u1, v0, v1);
                    BRepGProp_Face oriented(face);
                    gp_Pnt at; gp_Vec nv;
                    oriented.Normal((u0 + u1) / 2, (v0 + v1) / 2, at, nv);
                    gp_Dir normal = surf.Plane().Axis().Direction();
                    if (nv.Magnitude() > 1e-12) {
                        normal = gp_Dir(nv);
                    } else if (face.Orientation() == TopAbs_REVERSED) {
                        normal.Reverse();
                    }
                    M3DPut(row, 6, surf.Plane().Location().XYZ());
                    M3DPut(row, 9, normal.XYZ());
                    break;
                }
                case GeomAbs_Cylinder: {
                    const gp_Cylinder c = surf.Cylinder();
                    row[1] = 1;
                    M3DPut(row, 6, c.Location().XYZ());
                    M3DPut(row, 9, c.Axis().Direction().XYZ());
                    row[12] = c.Radius();
                    break;
                }
                case GeomAbs_Cone: {
                    const gp_Cone c = surf.Cone();
                    row[1] = 2;
                    M3DPut(row, 6, c.Apex().XYZ());
                    M3DPut(row, 9, c.Axis().Direction().XYZ());
                    row[12] = c.SemiAngle();
                    row[13] = c.RefRadius();
                    break;
                }
                case GeomAbs_Sphere: {
                    const gp_Sphere c = surf.Sphere();
                    row[1] = 3;
                    M3DPut(row, 6, c.Location().XYZ());
                    row[12] = c.Radius();
                    break;
                }
                default:
                    row[1] = 4;
                    break;
            }
        } else {
            const TopoDS_Edge edge = TopoDS::Edge(piece);
            if (BRep_Tool::Degenerated(edge)) return nil;
            BRepAdaptor_Curve curve(edge);
            const double first = curve.FirstParameter(), last = curve.LastParameter();
            row[2] = GCPnts_AbscissaPoint::Length(curve, first, last);
            M3DPut(row, 3, curve.Value(first).XYZ());
            M3DPut(row, 6, curve.Value(last).XYZ());
            // The middle by arc length (as edgeMidpoints).
            {
                GCPnts_AbscissaPoint half(curve, row[2] / 2.0, first);
                M3DPut(row, 16, (half.IsDone() ? curve.Value(half.Parameter())
                                                : curve.Value((first + last) / 2.0)).XYZ());
            }
            switch (curve.GetType()) {
                case GeomAbs_Line:
                    row[1] = 0;
                    break;
                case GeomAbs_Circle: {
                    const gp_Circ c = curve.Circle();
                    row[1] = 1;
                    M3DPut(row, 9, c.Location().XYZ());
                    M3DPut(row, 12, c.Axis().Direction().XYZ());
                    row[15] = c.Radius();
                    break;
                }
                default:
                    row[1] = 2;
                    break;
            }
        }
        return [NSData dataWithBytes:row length:sizeof(row)];
    } catch (...) {
        return nil;
    }
}

+ (nullable NSData *)minimumDistanceBetweenShape:(OCCTShape *)a
                                            kind:(NSInteger)kindA
                                           index:(NSInteger)indexA
                                        andShape:(OCCTShape *)b
                                            kind:(NSInteger)kindB
                                           index:(NSInteger)indexB {
    if (a == nil || b == nil) return nil;
    try {
        const TopoDS_Shape pa = M3DMeasurePiece(a->_shape, kindA, indexA);
        const TopoDS_Shape pb = M3DMeasurePiece(b->_shape, kindB, indexB);
        if (pa.IsNull() || pb.IsNull()) return nil;
        BRepExtrema_DistShapeShape dist(pa, pb);
        if (!dist.IsDone() || dist.NbSolution() < 1) return nil;
        double row[7];
        row[0] = dist.Value();
        M3DPut(row, 1, dist.PointOnShape1(1).XYZ());
        M3DPut(row, 4, dist.PointOnShape2(1).XYZ());
        return [NSData dataWithBytes:row length:sizeof(row)];
    } catch (...) {
        return nil;
    }
}


@end
