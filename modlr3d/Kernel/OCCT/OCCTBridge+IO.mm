//
//  OCCTBridge+IO.mm
//  modlr3d
//
//  Extracted from OCCTBridge.mm: STEP / IGES import & export and solid count.
//

#import "OCCTBridgeInternal.h"

@implementation OCCTBridge (IO)

+ (BOOL)writeSTEPShapes:(NSArray<OCCTShape *> *)shapes toPath:(NSString *)path {
    if (shapes.count == 0 || path.length == 0) return NO;
    try {
        STEPControl_Writer writer;
        for (OCCTShape *s in shapes) {
            if (s == nil || s->_shape.IsNull()) continue;
            if (writer.Transfer(s->_shape, STEPControl_AsIs) != IFSelect_RetDone) return NO;
        }
        return writer.Write(path.fileSystemRepresentation) == IFSelect_RetDone;
    } catch (...) {
        return NO;
    }
}

+ (BOOL)writeSTEPShapes:(NSArray<OCCTShape *> *)shapes
                  names:(NSArray<NSString *> *)names
                 colors:(NSArray<NSArray<NSNumber *> *> *)colors
                 toPath:(NSString *)path {
    return [self writeSTEPShapes:shapes names:names colors:colors faceColors:@[] toPath:path];
}

+ (BOOL)writeSTEPShapes:(NSArray<OCCTShape *> *)shapes
                  names:(NSArray<NSString *> *)names
                 colors:(NSArray<NSArray<NSNumber *> *> *)colors
             faceColors:(NSArray<NSArray<NSNumber *> *> *)faceColors
                 toPath:(NSString *)path {
    if (shapes.count == 0 || path.length == 0) return NO;
    try {
        // An XDE document: each shape gets a label, and the label carries
        // the name and the colour the STEP writer puts on its product.
        Handle(TDocStd_Document) document = new TDocStd_Document("BinXCAF");
        Handle(XCAFDoc_ShapeTool) shapeTool = XCAFDoc_DocumentTool::ShapeTool(document->Main());
        Handle(XCAFDoc_ColorTool) colorTool = XCAFDoc_DocumentTool::ColorTool(document->Main());
        NSUInteger index = 0;
        NSUInteger written = 0;
        for (OCCTShape *s in shapes) {
            NSUInteger i = index++;
            if (s == nil || s->_shape.IsNull()) continue;
            TDF_Label label = shapeTool->AddShape(s->_shape, Standard_False);
            if (label.IsNull()) return NO;
            written += 1;
            if (i < names.count && names[i].length > 0) {
                TDataStd_Name::Set(label, TCollection_ExtendedString(names[i].UTF8String, Standard_True));
            }
            auto unit = [](NSNumber *n) { double v = n.doubleValue; return v != v ? 0.0 : std::min(std::max(v, 0.0), 1.0); };
            if (i < colors.count && colors[i].count >= 3) {
                double alpha = colors[i].count >= 4 ? unit(colors[i][3]) : 1.0;
                // Given as sRGB: OCCT keeps colours linear and the STEP writer
                // encodes them again, so the file holds the numbers passed in
                // (as linear, 0.8 was written 0.906).
                Quantity_ColorRGBA color(Quantity_Color(unit(colors[i][0]), unit(colors[i][1]), unit(colors[i][2]),
                                                        Quantity_TOC_sRGB), (float)alpha);
                colorTool->SetColor(label, color, XCAFDoc_ColorGen);
            }
            // A face in its own colour is a sub-shape label under the
            // shape's, carrying a surface colour.
            if (i < faceColors.count && faceColors[i].count >= 5) {
                NSArray<NSNumber *> *rows = faceColors[i];
                // A shape that carries a placement is stored as the shape
                // without it plus a reference that places it, and
                // sub-shapes hang under the former. Taking the placement
                // off does not change the order the faces are met in.
                TDF_Label owner = label;
                TopoDS_Shape base = s->_shape;
                TDF_Label referred;
                if (XCAFDoc_ShapeTool::IsReference(label) && XCAFDoc_ShapeTool::GetReferredShape(label, referred)) {
                    owner = referred;
                    base = XCAFDoc_ShapeTool::GetShape(referred);
                }
                TopTools_IndexedMapOfShape faces;
                TopExp::MapShapes(base, TopAbs_FACE, faces);
                for (NSUInteger k = 0; k + 4 < rows.count; k += 5) {
                    const NSInteger faceIndex = rows[k].integerValue;
                    if (faceIndex < 1 || faceIndex > faces.Extent()) continue;
                    TDF_Label sub = shapeTool->AddSubShape(owner, faces((Standard_Integer)faceIndex));
                    if (sub.IsNull()) continue;
                    Quantity_ColorRGBA color(Quantity_Color(unit(rows[k + 1]), unit(rows[k + 2]), unit(rows[k + 3]),
                                                            Quantity_TOC_sRGB), (float)unit(rows[k + 4]));
                    colorTool->SetColor(sub, color, XCAFDoc_ColorSurf);
                }
            }
        }
        if (written == 0) return NO;
        STEPCAFControl_Writer writer;
        writer.SetNameMode(Standard_True);
        writer.SetColorMode(Standard_True);
        if (!writer.Transfer(document, STEPControl_AsIs)) return NO;
        return writer.Write(path.fileSystemRepresentation) == IFSelect_RetDone;
    } catch (...) {
        return NO;
    }
}

+ (NSArray<OCCTShape *> *)readSTEPFromPath:(NSString *)path {
    return [self readSTEPFromPath:path stats:nil];
}

static void M3DZeroLedger(NSMutableDictionary<NSString *, NSNumber *> *stats) {
    if (stats == nil) return;
    for (NSString *key in @[@"solids", @"sewnSolids", @"openShells", @"freeFaces", @"dropped"]) stats[key] = @0;
}

// Everything importable in `roots` — the shape(s) a STEP or IGES transfer
// produced — appended to `out`, each solid and each sheet its own body, with
// the ledger written into `stats` (nil to skip it).
//
// Imported geometry is a TRUST BOUNDARY: heal-and-validate each shape on
// the way in (one ShapeFix pass — FreeCAD heals at import too,
// docs/FREECAD_PLAYBOOK.md H1) and DROP what still doesn't validate, so a
// dirty export can't seed a body every later op chokes on.
//
// Every solid becomes its own body. Faces that belong to NO solid — a
// surface model, a part exported as a shell, the package body of an
// electronics footprint beside its declared pin solids, most of what IGES
// carries — are sewn together across all roots and closed into solids
// where the shell closes; what stays open is kept as a sheet and reported,
// not dropped. Until 2026-10-21 a STEP root with any solid silently lost
// its loose shells (SOT404.stp: 4 pins kept, the package body — declared a
// solid, but 17 faces that never close — gone without a word), and a
// shell-only file (SOT23.stp, 73 OPEN_SHELLs) became one body of
// unconnected faces instead of the 3.55 mm³ solid they stitch into.
//
// `sources`, when given, receives one entry per shape appended: the solid as
// the file declared it (before healing), or a null shape for anything
// stitched from loose faces. The name and colour lookup reads from it.
static void M3DCollectImportable(const TopoDS_Shape &roots,
                                  NSMutableArray<OCCTShape *> *out,
                                  NSMutableDictionary<NSString *, NSNumber *> *stats,
                                  std::vector<TopoDS_Shape> *sources = nullptr) {
    int solids = 0, sewnSolids = 0, openShells = 0, freeFaces = 0, dropped = 0;
    const auto appendFrom = [out, &dropped, sources](const TopoDS_Shape &candidate, const TopoDS_Shape &source) -> bool {
        if (!M3DFiniteBounds(candidate)) { ++dropped; return false; }
        const TopoDS_Shape valid = M3DHealAndValidate(candidate);
        if (valid.IsNull()) { ++dropped; return false; }
        OCCTShape *w = [OCCTShape new];
        w->_shape = valid;
        [out addObject:w];
        if (sources != nullptr) sources->push_back(source);
        return true;
    };
    const auto append = [&appendFrom](const TopoDS_Shape &candidate) -> bool {
        return appendFrom(candidate, TopoDS_Shape());
    };
    TopTools_IndexedMapOfShape inSolids;
    BRepBuilderAPI_Sewing sewing(1e-3);   // mm; the gaps a STEP writer leaves
    for (TopExp_Explorer ex(roots, TopAbs_SOLID); ex.More(); ex.Next()) {
        if (appendFrom(ex.Current(), ex.Current())) ++solids;
        TopExp::MapShapes(ex.Current(), TopAbs_FACE, inSolids);
    }
    for (TopExp_Explorer ex(roots, TopAbs_FACE); ex.More(); ex.Next()) {
        if (inSolids.Contains(ex.Current())) continue;
        sewing.Add(ex.Current());
        ++freeFaces;
    }
    if (freeFaces > 0) {
        sewing.Perform();
        const TopoDS_Shape sewed = sewing.SewedShape();
        // A sheet that will not validate as a whole is usually one bad
        // face — SOD_323.stp: a wire the sewing could not close, 1 face
        // of 48 — and it must not take the other 47 with it. Keep the
        // faces that validate, re-stitched, and count only the bad ones
        // as dropped.
        const auto appendSheet = [&](const TopoDS_Shape &sheet) {
            if (append(sheet)) { ++openShells; return; }
            --dropped;   // not lost yet: retried face by face
            BRepBuilderAPI_Sewing resew(1e-3);
            int kept = 0;
            for (TopExp_Explorer fx(sheet, TopAbs_FACE); fx.More(); fx.Next()) {
                if (BRepCheck_Analyzer(fx.Current()).IsValid()) { resew.Add(fx.Current()); ++kept; }
                else ++dropped;
            }
            if (kept == 0) return;
            resew.Perform();
            const TopoDS_Shape pieces = resew.SewedShape();
            TopTools_IndexedMapOfShape inPieces;
            for (TopExp_Explorer sx(pieces, TopAbs_SHELL); sx.More(); sx.Next()) {
                TopExp::MapShapes(sx.Current(), TopAbs_FACE, inPieces);
                if (append(sx.Current())) ++openShells;
            }
            for (TopExp_Explorer fx(pieces, TopAbs_FACE); fx.More(); fx.Next()) {
                if (inPieces.Contains(fx.Current())) continue;
                if (append(fx.Current())) ++openShells;
            }
        };
        TopTools_IndexedMapOfShape inShells;
        for (TopExp_Explorer ex(sewed, TopAbs_SHELL); ex.More(); ex.Next()) {
            const TopoDS_Shell shell = TopoDS::Shell(ex.Current());
            TopExp::MapShapes(shell, TopAbs_FACE, inShells);
            if (BRep_Tool::IsClosed(shell)) {
                BRepBuilderAPI_MakeSolid maker(shell);
                if (maker.IsDone()) {
                    TopoDS_Solid solid = maker.Solid();
                    // A shell wound inside out makes a negative solid:
                    // if infinity reads as "inside", flip it.
                    BRepClass3d_SolidClassifier classifier(solid);
                    classifier.PerformInfinitePoint(Precision::Confusion());
                    if (classifier.State() == TopAbs_IN) solid.Reverse();
                    if (append(solid)) { ++sewnSolids; continue; }
                    --dropped;   // its faces may still stand as a sheet
                }
            }
            appendSheet(shell);
        }
        // A face the sewing could attach to nothing is a sheet of one.
        for (TopExp_Explorer ex(sewed, TopAbs_FACE); ex.More(); ex.Next()) {
            if (inShells.Contains(ex.Current())) continue;
            if (append(ex.Current())) ++openShells;
        }
    }
    if (stats != nil) {
        stats[@"solids"] = @(solids);
        stats[@"sewnSolids"] = @(sewnSolids);
        stats[@"openShells"] = @(openShells);
        stats[@"freeFaces"] = @(freeFaces);
        stats[@"dropped"] = @(dropped);
    }
}

+ (NSArray<OCCTShape *> *)readSTEPFromPath:(NSString *)path
                                     stats:(NSMutableDictionary<NSString *, NSNumber *> *)stats {
    NSMutableArray<OCCTShape *> *out = [NSMutableArray array];
    M3DZeroLedger(stats);
    if (path.length == 0) return out;
    try {
        STEPControl_Reader reader;
        if (reader.ReadFile(path.fileSystemRepresentation) != IFSelect_RetDone) return out;
        reader.TransferRoots();
        TopoDS_Compound roots;
        BRep_Builder builder;
        builder.MakeCompound(roots);
        for (Standard_Integer i = 1; i <= reader.NbShapes(); ++i) {
            const TopoDS_Shape shape = reader.Shape(i);
            if (!shape.IsNull()) builder.Add(roots, shape);
        }
        M3DCollectImportable(roots, out, stats);
    } catch (...) {
        M3DZeroLedger(stats);
        return [NSMutableArray array];
    }
    return out;
}

// MARK: STEP names and colours (#133)

namespace {

struct M3DStepColor {
    bool set = false;
    double rgba[4] = {0, 0, 0, 1};
};

struct M3DStepMeta {
    std::string name;
    M3DStepColor color;
};

typedef NCollection_DataMap<TopoDS_Shape, M3DStepMeta, TopTools_ShapeMapHasher> M3DStepSolidMap;
typedef NCollection_DataMap<TopoDS_Shape, M3DStepColor, TopTools_ShapeMapHasher> M3DStepFaceMap;

// Names and colours belong to the part a label describes, however often
// and wherever it is placed, so both maps are keyed by the shape with its
// placement taken off.
TopoDS_Shape M3DStepKey(const TopoDS_Shape &shape) {
    return shape.Located(TopLoc_Location());
}

std::string M3DStepLabelName(const TDF_Label &label) {
    Handle(TDataStd_Name) attribute;
    if (!label.FindAttribute(TDataStd_Name::GetID(), attribute)) return std::string();
    const TCollection_ExtendedString &text = attribute->Get();
    std::vector<char> buffer((size_t)text.LengthOfCString() + 1, '\0');
    Standard_PCharacter cursor = buffer.data();
    text.ToUTF8CString(cursor);
    return std::string(buffer.data());
}

M3DStepColor M3DStepLabelColor(const Handle(XCAFDoc_ColorTool) &colorTool, const TDF_Label &label) {
    M3DStepColor out;
    Quantity_ColorRGBA color;
    if (!colorTool->GetColor(label, XCAFDoc_ColorSurf, color)
        && !colorTool->GetColor(label, XCAFDoc_ColorGen, color)) return out;
    // Read back as sRGB, the way the writer was given them.
    color.GetRGB().Values(out.rgba[0], out.rgba[1], out.rgba[2], Quantity_TOC_sRGB);
    out.rgba[3] = color.Alpha();
    out.set = true;
    return out;
}

// Walk the document's labels down to the shapes that hold geometry, adding
// each, placed, to `roots` and noting the name and colour of its solids and
// the colour of its faces. A label with no name or colour of its own takes
// the one handed down from the assembly above it.
void M3DStepWalk(const Handle(XCAFDoc_ShapeTool) &shapeTool, const Handle(XCAFDoc_ColorTool) &colorTool,
                  const TDF_Label &label, const TopLoc_Location &location,
                  const std::string &inheritedName, const M3DStepColor &inheritedColor,
                  BRep_Builder &builder, TopoDS_Compound &roots,
                  M3DStepSolidMap &solidMeta, M3DStepFaceMap &faceColor, int depth) {
    if (depth > 64) return;
    std::string name = M3DStepLabelName(label);
    if (name.empty()) name = inheritedName;
    M3DStepColor color = M3DStepLabelColor(colorTool, label);
    if (!color.set) color = inheritedColor;

    if (XCAFDoc_ShapeTool::IsReference(label)) {
        TDF_Label referred;
        if (!XCAFDoc_ShapeTool::GetReferredShape(label, referred)) return;
        M3DStepWalk(shapeTool, colorTool, referred, location * XCAFDoc_ShapeTool::GetLocation(label),
                     name, color, builder, roots, solidMeta, faceColor, depth + 1);
        return;
    }
    if (XCAFDoc_ShapeTool::IsAssembly(label)) {
        TDF_LabelSequence components;
        XCAFDoc_ShapeTool::GetComponents(label, components, Standard_False);
        for (Standard_Integer i = 1; i <= components.Length(); ++i) {
            M3DStepWalk(shapeTool, colorTool, components.Value(i), location,
                         name, color, builder, roots, solidMeta, faceColor, depth + 1);
        }
        return;
    }
    const TopoDS_Shape shape = XCAFDoc_ShapeTool::GetShape(label);
    if (shape.IsNull()) return;
    builder.Add(roots, shape.Moved(location));
    for (TopExp_Explorer ex(shape, TopAbs_SOLID); ex.More(); ex.Next()) {
        const TopoDS_Shape key = M3DStepKey(ex.Current());
        if (solidMeta.IsBound(key)) continue;
        M3DStepMeta meta;
        meta.name = name;
        meta.color = color;
        solidMeta.Bind(key, meta);
    }
    // Sub-shape labels: a solid inside a compound with a name or colour of
    // its own, or faces in their own colours.
    TDF_LabelSequence subs;
    XCAFDoc_ShapeTool::GetSubShapes(label, subs);
    for (Standard_Integer i = 1; i <= subs.Length(); ++i) {
        const TopoDS_Shape sub = XCAFDoc_ShapeTool::GetShape(subs.Value(i));
        if (sub.IsNull()) continue;
        const std::string subName = M3DStepLabelName(subs.Value(i));
        const M3DStepColor subColor = M3DStepLabelColor(colorTool, subs.Value(i));
        bool hasSolid = false;
        for (TopExp_Explorer ex(sub, TopAbs_SOLID); ex.More(); ex.Next()) {
            hasSolid = true;
            const TopoDS_Shape key = M3DStepKey(ex.Current());
            if (!solidMeta.IsBound(key)) continue;
            M3DStepMeta &meta = solidMeta.ChangeFind(key);
            if (!subName.empty() && sub.ShapeType() == TopAbs_SOLID) meta.name = subName;
            if (subColor.set) meta.color = subColor;
        }
        if (hasSolid || !subColor.set) continue;
        for (TopExp_Explorer ex(sub, TopAbs_FACE); ex.More(); ex.Next()) {
            faceColor.Bind(M3DStepKey(ex.Current()), subColor);
        }
    }
}

// A point inside `face` and the outward normal there: where a painted
// face is found again on the body's mesh.
bool M3DStepFaceSample(const TopoDS_Face &face, gp_Pnt &point, gp_Dir &normal) {
    Standard_Real u0 = 0, u1 = 0, v0 = 0, v1 = 0;
    BRepTools::UVBounds(face, u0, u1, v0, v1);
    if (Precision::IsInfinite(u0) || Precision::IsInfinite(u1)
        || Precision::IsInfinite(v0) || Precision::IsInfinite(v1)) return false;
    BRepAdaptor_Surface surface(face);
    BRepClass_FaceClassifier classifier;
    static const double fractions[] = {0.5, 0.25, 0.75, 0.125, 0.375, 0.625, 0.875};
    for (double fu : fractions) {
        for (double fv : fractions) {
            const gp_Pnt2d uv(u0 + (u1 - u0) * fu, v0 + (v1 - v0) * fv);
            classifier.Perform(face, uv, Precision::Confusion());
            if (classifier.State() != TopAbs_IN) continue;
            gp_Pnt p;
            gp_Vec du, dv;
            surface.D1(uv.X(), uv.Y(), p, du, dv);
            gp_Vec n = du.Crossed(dv);
            if (n.Magnitude() < 1e-12) continue;
            if (face.Orientation() == TopAbs_REVERSED) n.Reverse();
            point = p;
            normal = gp_Dir(n);
            return true;
        }
    }
    return false;
}

OCCTImportedPart *M3DStepPart(const TopoDS_Shape &source,
                               const M3DStepSolidMap &solidMeta, const M3DStepFaceMap &faceColor) {
    OCCTImportedPart *part = [OCCTImportedPart new];
    if (source.IsNull()) return part;
    const TopoDS_Shape key = M3DStepKey(source);
    if (solidMeta.IsBound(key)) {
        const M3DStepMeta &meta = solidMeta.Find(key);
        NSString *name = [NSString stringWithUTF8String:meta.name.c_str()];
        if (name != nil) part->_name = name;
        if (meta.color.set) {
            part->_color = @[@(meta.color.rgba[0]), @(meta.color.rgba[1]), @(meta.color.rgba[2]), @(meta.color.rgba[3])];
        }
    }
    if (faceColor.IsEmpty()) return part;
    std::vector<double> rows;
    for (TopExp_Explorer ex(source, TopAbs_FACE); ex.More(); ex.Next()) {
        const TopoDS_Shape faceKey = M3DStepKey(ex.Current());
        if (!faceColor.IsBound(faceKey)) continue;
        const TopoDS_Face face = TopoDS::Face(ex.Current());
        gp_Pnt point;
        gp_Dir normal(0, 0, 1);
        if (!M3DStepFaceSample(face, point, normal)) continue;
        GProp_GProps props;
        BRepGProp::SurfaceProperties(face, props);
        const M3DStepColor &color = faceColor.Find(faceKey);
        const double row[11] = {point.X(), point.Y(), point.Z(), normal.X(), normal.Y(), normal.Z(),
                                color.rgba[0], color.rgba[1], color.rgba[2], color.rgba[3], props.Mass()};
        rows.insert(rows.end(), row, row + 11);
    }
    part->_faces = [NSData dataWithBytes:rows.data() length:rows.size() * sizeof(double)];
    return part;
}

}  // namespace

+ (NSArray<OCCTShape *> *)readSTEPFromPath:(NSString *)path
                                     stats:(NSMutableDictionary<NSString *, NSNumber *> *)stats
                                     parts:(NSMutableArray<OCCTImportedPart *> *)parts {
    [parts removeAllObjects];
    M3DZeroLedger(stats);
    if (path.length == 0) return [NSMutableArray array];
    // Read through OCCT's XDE document, which keeps each product's name
    // and the colours on solids and faces. The geometry then goes through
    // the same collector as the plain read.
    try {
        NSMutableArray<OCCTShape *> *out = [NSMutableArray array];
        STEPCAFControl_Reader reader;
        reader.SetColorMode(Standard_True);
        reader.SetNameMode(Standard_True);
        reader.SetLayerMode(Standard_False);
        reader.SetPropsMode(Standard_False);
        reader.SetGDTMode(Standard_False);
        reader.SetMatMode(Standard_False);
        if (reader.ReadFile(path.fileSystemRepresentation) == IFSelect_RetDone) {
            Handle(TDocStd_Document) document = new TDocStd_Document("BinXCAF");
            if (reader.Transfer(document)) {
                Handle(XCAFDoc_ShapeTool) shapeTool = XCAFDoc_DocumentTool::ShapeTool(document->Main());
                Handle(XCAFDoc_ColorTool) colorTool = XCAFDoc_DocumentTool::ColorTool(document->Main());
                TopoDS_Compound roots;
                BRep_Builder builder;
                builder.MakeCompound(roots);
                M3DStepSolidMap solidMeta;
                M3DStepFaceMap faceColor;
                TDF_LabelSequence free;
                shapeTool->GetFreeShapes(free);
                for (Standard_Integer i = 1; i <= free.Length(); ++i) {
                    M3DStepWalk(shapeTool, colorTool, free.Value(i), TopLoc_Location(), std::string(), M3DStepColor(),
                                 builder, roots, solidMeta, faceColor, 0);
                }
                std::vector<TopoDS_Shape> sources;
                M3DCollectImportable(roots, out, stats, &sources);
                if (out.count > 0 && sources.size() == out.count) {
                    for (const TopoDS_Shape &source : sources) {
                        [parts addObject:M3DStepPart(source, solidMeta, faceColor)];
                    }
                    return out;
                }
            }
        }
    } catch (...) {
    }
    // Nothing that way (a file the document reader will not take): the
    // plain read, with nothing known about names or colours.
    [parts removeAllObjects];
    NSArray<OCCTShape *> *plain = [self readSTEPFromPath:path stats:stats];
    for (NSUInteger i = 0; i < plain.count; ++i) [parts addObject:[OCCTImportedPart new]];
    return plain;
}

// MARK: - IGES interchange

+ (BOOL)writeIGESShapes:(NSArray<OCCTShape *> *)shapes toPath:(NSString *)path {
    if (shapes.count == 0 || path.length == 0) return NO;
    try {
        IGESControl_Controller::Init();
        // Unit "MM"; write mode 1 = solids as B-rep (MSBO entities).
        IGESControl_Writer writer("MM", 1);
        bool any = false;
        for (OCCTShape *s in shapes) {
            if (s == nil || s->_shape.IsNull()) continue;
            if (!writer.AddShape(s->_shape)) return NO;
            any = true;
        }
        if (!any) return NO;
        writer.ComputeModel();
        return writer.Write(path.fileSystemRepresentation) ? YES : NO;
    } catch (...) {
        return NO;
    }
}

+ (NSArray<OCCTShape *> *)readIGESFromPath:(NSString *)path {
    return [self readIGESFromPath:path stats:nil];
}

// IGES mostly arrives as loose trimmed surfaces, which is exactly the case
// the collector sews; a file with declared solids keeps them.
+ (NSArray<OCCTShape *> *)readIGESFromPath:(NSString *)path
                                     stats:(NSMutableDictionary<NSString *, NSNumber *> *)stats {
    NSMutableArray<OCCTShape *> *out = [NSMutableArray array];
    M3DZeroLedger(stats);
    if (path.length == 0) return out;
    try {
        IGESControl_Controller::Init();
        IGESControl_Reader reader;
        if (reader.ReadFile(path.fileSystemRepresentation) != IFSelect_RetDone) return out;
        reader.TransferRoots();
        const TopoDS_Shape shape = reader.OneShape();
        if (shape.IsNull()) return out;
        M3DCollectImportable(shape, out, stats);
    } catch (...) {
        M3DZeroLedger(stats);
        return [NSMutableArray array];
    }
    return out;
}

+ (NSInteger)solidCountOfShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return 0;
    NSInteger n = 0;
    for (TopExp_Explorer ex(shape->_shape, TopAbs_SOLID); ex.More(); ex.Next()) ++n;
    return n;
}

// MARK: - Geometry health (docs/FREECAD_PLAYBOOK.md D1)

// Enumerator-derived name for a BRepCheck status. Written from the OCCT enum
// itself (BRepCheck_Status.hxx), so the strings track the kernel, not any
// other tool's UI copy.

@end
