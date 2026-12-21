//
//  OCCTBridge+Diagnostics.mm
//  modlr3d
//
//  Extracted from OCCTBridge.mm: health report, B-rep count guard, and DEBUG hooks.
//

#import "OCCTBridgeInternal.h"

@implementation OCCTBridge (Diagnostics)

static NSString *M3DCheckStatusName(BRepCheck_Status status) {
    switch (status) {
        case BRepCheck_NoError: return @"noError";
        case BRepCheck_InvalidPointOnCurve: return @"invalidPointOnCurve";
        case BRepCheck_InvalidPointOnCurveOnSurface: return @"invalidPointOnCurveOnSurface";
        case BRepCheck_InvalidPointOnSurface: return @"invalidPointOnSurface";
        case BRepCheck_No3DCurve: return @"no3DCurve";
        case BRepCheck_Multiple3DCurve: return @"multiple3DCurve";
        case BRepCheck_Invalid3DCurve: return @"invalid3DCurve";
        case BRepCheck_NoCurveOnSurface: return @"noCurveOnSurface";
        case BRepCheck_InvalidCurveOnSurface: return @"invalidCurveOnSurface";
        case BRepCheck_InvalidCurveOnClosedSurface: return @"invalidCurveOnClosedSurface";
        case BRepCheck_InvalidSameRangeFlag: return @"invalidSameRangeFlag";
        case BRepCheck_InvalidSameParameterFlag: return @"invalidSameParameterFlag";
        case BRepCheck_InvalidDegeneratedFlag: return @"invalidDegeneratedFlag";
        case BRepCheck_FreeEdge: return @"freeEdge";
        case BRepCheck_InvalidMultiConnexity: return @"invalidMultiConnexity";
        case BRepCheck_InvalidRange: return @"invalidRange";
        case BRepCheck_EmptyWire: return @"emptyWire";
        case BRepCheck_RedundantEdge: return @"redundantEdge";
        case BRepCheck_SelfIntersectingWire: return @"selfIntersectingWire";
        case BRepCheck_NoSurface: return @"noSurface";
        case BRepCheck_InvalidWire: return @"invalidWire";
        case BRepCheck_RedundantWire: return @"redundantWire";
        case BRepCheck_IntersectingWires: return @"intersectingWires";
        case BRepCheck_InvalidImbricationOfWires: return @"invalidImbricationOfWires";
        case BRepCheck_EmptyShell: return @"emptyShell";
        case BRepCheck_RedundantFace: return @"redundantFace";
        case BRepCheck_InvalidImbricationOfShells: return @"invalidImbricationOfShells";
        case BRepCheck_UnorientableShape: return @"unorientableShape";
        case BRepCheck_NotClosed: return @"notClosed";
        case BRepCheck_NotConnected: return @"notConnected";
        case BRepCheck_SubshapeNotInShape: return @"subshapeNotInShape";
        case BRepCheck_BadOrientation: return @"badOrientation";
        case BRepCheck_BadOrientationOfSubshape: return @"badOrientationOfSubshape";
        case BRepCheck_InvalidPolygonOnTriangulation: return @"invalidPolygonOnTriangulation";
        case BRepCheck_InvalidToleranceValue: return @"invalidToleranceValue";
        case BRepCheck_EnclosedRegion: return @"enclosedRegion";
        case BRepCheck_CheckFail: return @"checkFail";
    }
    return @"unknownStatus";
}

static NSString *M3DBOPStatusName(BOPAlgo_CheckStatus status) {
    switch (status) {
        case BOPAlgo_CheckUnknown: return @"unknown";
        case BOPAlgo_BadType: return @"badType";
        case BOPAlgo_SelfIntersect: return @"selfIntersect";
        case BOPAlgo_TooSmallEdge: return @"tooSmallEdge";
        case BOPAlgo_NonRecoverableFace: return @"nonRecoverableFace";
        case BOPAlgo_IncompatibilityOfVertex: return @"incompatibilityOfVertex";
        case BOPAlgo_IncompatibilityOfEdge: return @"incompatibilityOfEdge";
        case BOPAlgo_IncompatibilityOfFace: return @"incompatibilityOfFace";
        case BOPAlgo_OperationAborted: return @"operationAborted";
        case BOPAlgo_GeomAbs_C0: return @"c0Continuity";
        case BOPAlgo_InvalidCurveOnSurface: return @"invalidCurveOnSurface";
        case BOPAlgo_NotValid: return @"notValid";
    }
    return @"unknownStatus";
}

static NSString *M3DShapeTypeWord(TopAbs_ShapeEnum type) {
    switch (type) {
        case TopAbs_COMPOUND: return @"Compound";
        case TopAbs_COMPSOLID: return @"CompSolid";
        case TopAbs_SOLID: return @"Solid";
        case TopAbs_SHELL: return @"Shell";
        case TopAbs_FACE: return @"Face";
        case TopAbs_WIRE: return @"Wire";
        case TopAbs_EDGE: return @"Edge";
        case TopAbs_VERTEX: return @"Vertex";
        case TopAbs_SHAPE: return @"Shape";
    }
    return @"Shape";
}

// Names a sub-shape "Face3"/"Edge17": the 1-based index into the ROOT shape's
// indexed map of that type. Stable for a given shape, and what lets a report
// reader (or a test) point at the exact offender. Maps are built lazily, one
// per type actually named.
class M3DSubshapeNamer {
public:
    explicit M3DSubshapeNamer(const TopoDS_Shape &root) : myRoot(root) {}
    NSString *name(const TopoDS_Shape &sub) {
        const TopAbs_ShapeEnum type = sub.ShapeType();
        NSString *word = M3DShapeTypeWord(type);
        if (type == TopAbs_COMPOUND || type == TopAbs_COMPSOLID) return word;
        TopTools_IndexedMapOfShape &map = myMaps[type];
        if (map.IsEmpty()) TopExp::MapShapes(myRoot, type, map);
        const Standard_Integer index = map.FindIndex(sub);
        // Index 0 = not a sub-shape of the root (shouldn't happen; the type
        // word alone is still more useful than a crash).
        return index > 0 ? [NSString stringWithFormat:@"%@%d", word, (int)index] : word;
    }
private:
    TopoDS_Shape myRoot;
    std::map<TopAbs_ShapeEnum, TopTools_IndexedMapOfShape> myMaps;
};

// A pathological shape can carry thousands of faults; past this the report
// stops saying anything new and starts being the problem.
static const NSUInteger kM3DMaxFindings = 200;

+ (NSDictionary<NSString *, id> *)healthReportForShape:(OCCTShape *)shape
                                           runBOPCheck:(BOOL)runBOPCheck {
    NSMutableDictionary<NSString *, id> *report = [NSMutableDictionary dictionary];
    report[@"bopCheckRan"] = @NO;
    if (shape == nil || shape->_shape.IsNull()) {
        report[@"valid"] = @NO;
        report[@"error"] = @"null shape";
        return report;
    }
    // The render mesh stored on the shape is not model data; report on the
    // geometry (see M3DIsValid). The copy has the same sub-shape order, so
    // "Edge21" names the same edge either way.
    TopoDS_Shape bare;
    try {
        if (M3DHasTriangulation(shape->_shape)) bare = M3DWithoutMesh(shape->_shape);
    } catch (...) {
        bare.Nullify();
    }
    const TopoDS_Shape &root = bare.IsNull() ? shape->_shape : bare;
    try {
        // Cheap context first — these frame every finding (a 0-volume "solid"
        // or a 1e-2 max tolerance is often the whole diagnosis by itself).
        NSMutableDictionary *counts = [NSMutableDictionary dictionary];
        const struct { TopAbs_ShapeEnum type; NSString *key; } kinds[] = {
            {TopAbs_SOLID, @"solids"}, {TopAbs_SHELL, @"shells"},
            {TopAbs_FACE, @"faces"}, {TopAbs_WIRE, @"wires"},
            {TopAbs_EDGE, @"edges"}, {TopAbs_VERTEX, @"vertices"},
        };
        for (const auto &kind : kinds) {
            // MapShapes, not an explorer walk: the explorer visits a shared
            // sub-shape once PER PARENT (a box counts 24 edges), the indexed
            // map once — and once is what "12 edges" means to a reader.
            TopTools_IndexedMapOfShape map;
            TopExp::MapShapes(root, kind.type, map);
            counts[kind.key] = @((NSInteger)map.Extent());
        }
        report[@"counts"] = counts;
        report[@"volumeMM3"] = @(M3DVolume(root));
        ShapeAnalysis_ShapeTolerance tolAnalysis;
        report[@"tolerance"] = @{
            @"min": @(tolAnalysis.Tolerance(root, -1)),
            @"avg": @(tolAnalysis.Tolerance(root, 0)),
            @"max": @(tolAnalysis.Tolerance(root, 1)),
        };

        // Free boundary wires: a healthy solid has none, and an open shell's
        // open wires ARE its holes — each one is one boundary loop.
        try {
            ShapeAnalysis_FreeBounds freeBounds(root);
            NSInteger open = 0, closed = 0;
            const TopoDS_Compound openWires = freeBounds.GetOpenWires();
            if (!openWires.IsNull()) {
                for (TopoDS_Iterator it(openWires); it.More(); it.Next()) ++open;
            }
            const TopoDS_Compound closedWires = freeBounds.GetClosedWires();
            if (!closedWires.IsNull()) {
                for (TopoDS_Iterator it(closedWires); it.More(); it.Next()) ++closed;
            }
            report[@"openFreeWires"] = @(open);
            report[@"closedFreeWires"] = @(closed);
        } catch (...) {
            // Advisory only; the validity check below still runs.
        }

        // One analyzer for the whole walk: it computes per-sub-shape results
        // at construction, so every query below is a lookup, not a re-check.
        BRepCheck_Analyzer analyzer(root);
        const bool valid = analyzer.IsValid() == Standard_True;
        report[@"valid"] = @(valid);

        NSMutableArray *findings = [NSMutableArray array];
        if (!valid) {
            M3DSubshapeNamer namer(root);
            TopTools_MapOfShape visited;
            std::function<void(const TopoDS_Shape &)> walk =
                [&](const TopoDS_Shape &current) {
                if (findings.count >= kM3DMaxFindings) return;
                // Shared sub-shapes (an edge under two faces) are reached
                // repeatedly by the recursion; report each once.
                if (!visited.Add(current)) return;

                // The status a shape carries IN ITSELF.
                const Handle(BRepCheck_Result) own = analyzer.Result(current);
                if (!own.IsNull()) {
                    for (NCollection_List<BRepCheck_Status>::Iterator it(own->Status());
                         it.More(); it.Next()) {
                        if (it.Value() == BRepCheck_NoError) continue;
                        [findings addObject:@{
                            @"subshape": namer.name(current),
                            @"type": M3DShapeTypeWord(current.ShapeType()),
                            @"status": M3DCheckStatusName(it.Value()),
                        }];
                    }
                }

                // The status a sub-shape carries IN THIS PARENT. OCCT stores
                // these against the (sub, context) pair — a wire can be fine
                // alone and self-intersecting in its face — so they are only
                // reachable through the context iterator, filtered to the
                // parent being walked.
                std::vector<TopAbs_ShapeEnum> subTypes;
                switch (current.ShapeType()) {
                    case TopAbs_SOLID: subTypes = {TopAbs_SHELL}; break;
                    case TopAbs_FACE:
                        subTypes = {TopAbs_WIRE, TopAbs_EDGE, TopAbs_VERTEX};
                        break;
                    case TopAbs_EDGE: subTypes = {TopAbs_VERTEX}; break;
                    default: break;
                }
                for (TopAbs_ShapeEnum subType : subTypes) {
                    for (TopExp_Explorer ex(current, subType); ex.More(); ex.Next()) {
                        const Handle(BRepCheck_Result) sub = analyzer.Result(ex.Current());
                        if (sub.IsNull()) continue;
                        for (sub->InitContextIterator(); sub->MoreShapeInContext();
                             sub->NextShapeInContext()) {
                            if (!sub->ContextualShape().IsSame(current)) continue;
                            for (NCollection_List<BRepCheck_Status>::Iterator it(sub->StatusOnShape());
                                 it.More(); it.Next()) {
                                if (it.Value() == BRepCheck_NoError) continue;
                                if (findings.count >= kM3DMaxFindings) return;
                                [findings addObject:@{
                                    @"subshape": namer.name(ex.Current()),
                                    @"type": M3DShapeTypeWord(ex.Current().ShapeType()),
                                    @"status": M3DCheckStatusName(it.Value()),
                                    @"context": namer.name(current),
                                }];
                            }
                        }
                    }
                }

                for (TopoDS_Iterator it(current); it.More(); it.Next()) {
                    walk(it.Value());
                }
            };
            walk(root);
            if (findings.count >= kM3DMaxFindings) {
                report[@"findingsTruncated"] = @YES;
            }
        }
        report[@"findings"] = findings;

        // The BOP check finds what BRepCheck cannot (self-intersections,
        // too-small edges) but is SLOW and advisory — run it only on request
        // and only on a shape BRepCheck already passed, under the kernel
        // deadline so a pathological case aborts instead of hanging.
        if (runBOPCheck && valid) {
            try {
                // The analyzer works on a copy: it may touch the shape's
                // shared internals, and this report must never mutate the
                // solid it is reporting on.
                const TopoDS_Shape copy = BRepBuilderAPI_Copy(root).Shape();
                BOPAlgo_ArgumentAnalyzer bop;
                bop.SetShape1(copy);
                bop.ArgumentTypeMode() = Standard_True;
                bop.SelfInterMode() = Standard_True;
                bop.SmallEdgeMode() = Standard_True;
                bop.RebuildFaceMode() = Standard_True;
                bop.ContinuityMode() = Standard_True;
                bop.TangentMode() = Standard_True;
                bop.MergeVertexMode() = Standard_True;
                bop.MergeEdgeMode() = Standard_True;
                bop.CurveOnSurfaceMode() = Standard_True;
                bop.SetRunParallel(Standard_True);
                M3DDeadlineProgress *deadline =
                    new M3DDeadlineProgress(kM3DKernelDeadlineSeconds);
                Handle(Message_ProgressIndicator) progress(deadline);
                bop.Perform(progress->Start());
                if (deadline->Fired()) {
                    report[@"bopCheckError"] = @"deadline exceeded";
                } else {
                    report[@"bopCheckRan"] = @YES;
                    NSMutableArray *bopFindings = [NSMutableArray array];
                    if (bop.HasFaulty()) {
                        // Faulty shapes belong to the COPY — index against it,
                        // not the original, or FindIndex answers 0.
                        M3DSubshapeNamer copyNamer(copy);
                        for (BOPAlgo_ListIteratorOfListOfCheckResult it(bop.GetCheckResult());
                             it.More(); it.Next()) {
                            NSString *status = M3DBOPStatusName(it.Value().GetCheckStatus());
                            for (TopTools_ListIteratorOfListOfShape faulty(
                                     it.Value().GetFaultyShapes1());
                                 faulty.More(); faulty.Next()) {
                                if (bopFindings.count >= kM3DMaxFindings) break;
                                [bopFindings addObject:@{
                                    @"subshape": copyNamer.name(faulty.Value()),
                                    @"type": M3DShapeTypeWord(faulty.Value().ShapeType()),
                                    @"status": status,
                                }];
                            }
                        }
                    }
                    report[@"bopFindings"] = bopFindings;
                }
            } catch (const Standard_Failure &failure) {
                const char *message = failure.GetMessageString();
                report[@"bopCheckError"] = [NSString stringWithFormat:@"%s: %s",
                    failure.ExceptionType(),
                    (message && message[0]) ? message : "no kernel message"];
            } catch (...) {
                report[@"bopCheckError"] = @"the BOP check threw";
            }
        }
    } catch (const Standard_Failure &failure) {
        report[@"valid"] = @NO;
        const char *message = failure.GetMessageString();
        report[@"error"] = [NSString stringWithFormat:@"%s: %s",
            failure.ExceptionType(),
            (message && message[0]) ? message : "no kernel message"];
    } catch (...) {
        report[@"valid"] = @NO;
        report[@"error"] = @"the health check threw";
    }
    return report;
}

// Trust-boundary pre-check (fuzz family "count-*"): the ASCII brep format is
// full of declared counts — section headers ("Curve2ds 2147483647") AND
// per-record fields deep inside the data — and OCCT's readers loop or
// allocate on the DECLARED value without consulting the progress indicator,
// so the read deadline cannot fire: an inflated section count spins a 2KB
// blob for minutes, and an inflated in-record count crashes the process
// outright (both found by OCCTFuzzTests). Two tiers, both structural:
//
//  1. A NAMED section's count is the number of serialized records, each at
//     least a byte, so a count above the blob's byte length is impossible.
//  2. Any OTHER pure-integer token is an index, a per-record count, or a
//     flag — or a coordinate that happened to print without a fraction
//     ("5000" for a 5m part), which is why the strict length bound cannot
//     apply globally. The loose ceiling max(length, 10^7) is above any
//     legitimate coordinate/index this app can produce (10^7 mm = 10 km;
//     counts of 10^7 need 10^7 bytes, which raises the ceiling with them)
//     and below every crash/hang value the fuzz corpus found (>= 10^9).
//
// Floats never match either tier — their tokens carry '.' or an exponent.
// TShapes' signed refs ("-3") parse negative and pass; OCCT rejects those
// cheaply on its own. One pass, reject before OCCT parses.
bool M3DPlausibleSectionCounts(NSData *data) {
    static const char *const kSections[] = {
        "Locations", "Curve2ds", "Curves", "Polygon3D",
        "PolygonOnTriangulations", "Surfaces", "Triangulations", "TShapes",
    };
    const char *bytes = (const char *)data.bytes;
    const long long length = (long long)data.length;
    // NON-TEXT bytes: `BRepTools::Write` emits pure printable ASCII plus
    // whitespace, so any other byte is structurally impossible in a valid
    // blob — but istringstream passes it straight through, where a NUL splits
    // a numeric token mid-value and a high byte (0xFF) derails the tokenizer,
    // both into crashes (fuzz nul-at-*, flip-*=FF). Reject anything outside
    // {tab, LF, CR, 0x20–0x7E} in one pass, before OCCT sees a byte of it.
    for (long long k = 0; k < length; ++k) {
        const unsigned char ch = (unsigned char)bytes[k];
        if (ch == '\t' || ch == '\n' || ch == '\r') continue;
        if (ch < 0x20 || ch > 0x7E) return false;
    }
    const long long looseCeiling = length > 10'000'000 ? length : 10'000'000;
    long long i = 0;
    bool atLineStart = true;
    // What gates the trim-bound exemption: the section (Curve2ds / Curves),
    // whether this line is a trimmed-curve record (first token "8"), and how
    // many tokens came before this one on it.
    bool curveSection = false;
    bool trimmedRecord = false;
    long long tokenInLine = 0;
    while (i < length) {
        if (isspace((unsigned char)bytes[i])) {
            atLineStart = (bytes[i] == '\n');
            ++i;
            continue;
        }
        const long long start = i;
        while (i < length && !isspace((unsigned char)bytes[i])) ++i;
        const long long tokenLen = i - start;
        if (atLineStart || start == 0) {
            tokenInLine = 0;
            trimmedRecord = tokenLen == 1 && bytes[start] == '8';
        } else {
            ++tokenInLine;
        }

        // A section keyword at line start arms the strict bound for the
        // integer token that follows it on the same line.
        bool strict = false;
        if (atLineStart) {
            for (const char *section : kSections) {
                if (tokenLen == (long long)strlen(section)
                    && memcmp(bytes + start, section, (size_t)tokenLen) == 0) {
                    strict = true;
                    curveSection = strcmp(section, "Curve2ds") == 0
                        || strcmp(section, "Curves") == 0;
                    break;
                }
            }
        }
        atLineStart = false;
        if (strict) {
            // Peek the next token on this line; a non-integer just falls
            // through to the normal scan.
            long long j = i;
            while (j < length && (bytes[j] == ' ' || bytes[j] == '\t')) ++j;
            long long numStart = j;
            while (j < length && isdigit((unsigned char)bytes[j])) ++j;
            const long long numLen = j - numStart;
            if (numLen > 0 && numLen < 20
                && (j == length || isspace((unsigned char)bytes[j]))) {
                char buffer[24];
                memcpy(buffer, bytes + numStart, (size_t)numLen);
                buffer[numLen] = '\0';
                errno = 0;
                const long long count = strtoll(buffer, nullptr, 10);
                if (errno == ERANGE || count > length) return false;
                i = j;
                continue;
            }
            if (numLen >= 20) return false;  // absurd digit run
        }

        // TShapes references are an ORIENTATION MARKER ({*,+,-}) glued to a
        // table index: "+3", "-3", "*2". OCCT indexes the shape table with
        // that number UNCHECKED, so an out-of-range or NEGATIVE index is a
        // straight segfault (fuzz cases ref-*-huge, ref-+-big, ref-+-neg).
        // The index counts serialized records, so it is bounded by the blob's
        // byte length — the STRICT bound, tighter than the loose ceiling a
        // bare integer coordinate gets. Distinguish them by the marker: a
        // marked token is a ref (strict), a bare integer is a
        // count/coordinate (loose). A valid blob never doubles a sign/marker
        // ("+-5") nor uses a negative index, so both are rejected
        // structurally — magnitude alone can't catch index -5.
        long long p = start;
        const bool markedRef =
            (bytes[p] == '*' || bytes[p] == '+' || bytes[p] == '-');
        if (markedRef) ++p;
        bool negativeIndex = false;
        if (p < i && (bytes[p] == '+' || bytes[p] == '-')) {
            negativeIndex = (bytes[p] == '-');
            ++p;
        }
        if (p == i) continue;  // only markers/signs, no digits
        bool digitsOnly = true;
        for (long long j = p; j < i; ++j) {
            if (!isdigit((unsigned char)bytes[j])) { digitsOnly = false; break; }
        }
        if (!digitsOnly) {
            // Not a pure integer. Two narrow, unambiguous rejections; anything
            // else (keywords, well-formed finite floats, and OCCT's own glued
            // codes like "4CN" edge-continuity) is left for OCCT to read:
            //   - A "0x…" HEX prefix: strtod parses it as a hex float but
            //     OCCT's istream>> reads only the leading "0" and chokes on
            //     'x', desyncing the tokenizer into reading a count/index from
            //     garbage — a crash records later (fuzz numeric-hex). No valid
            //     BRep token is hex.
            //   - A token strtod consumes WHOLLY into a NON-FINITE double
            //     ("1e999" → inf, bare "inf"/"nan"): inf coordinates crash
            //     geometry reconstruction inside BRepTools::Read, before the
            //     finite-bounds guard sees the shape (fuzz numeric-1e999). A
            //     partial parse ("4CN" → 4, stops at 'C') is finite and kept.
            long long h = start;
            if (bytes[h] == '+' || bytes[h] == '-') ++h;
            if (h + 1 < i && bytes[h] == '0'
                && (bytes[h + 1] == 'x' || bytes[h + 1] == 'X')) {
                return false;
            }
            if (tokenLen < 64) {
                char fbuf[64];
                memcpy(fbuf, bytes + start, (size_t)tokenLen);
                fbuf[tokenLen] = '\0';
                char *fend = nullptr;
                const double d = strtod(fbuf, &fend);
                if (fend == fbuf + tokenLen && !isfinite(d)) return false;
            }
            continue;  // words, finite floats, OCCT glued codes
        }
        if (negativeIndex) return false;  // a negative index/ref is invalid
        const long long numLen = i - p;
        if (numLen >= 20) return false;   // > 19 digits: overflow by size
        char buffer[24];
        memcpy(buffer, bytes + p, (size_t)numLen);
        buffer[numLen] = '\0';
        errno = 0;
        const long long value = strtoll(buffer, nullptr, 10);
        // One exemption: exactly ±10000000, the bounds OCCT writes on a
        // trimmed line BRepOffset makes — "8 -10000000 10000000" in Curve2ds
        // and Curves, the only place an Offset Face blob has them. Bounded by
        // the blob's length they refused valid blobs, and the body reopened
        // as a mesh (2026-12-03). Exactly there and nowhere else: a marked
        // token anywhere in TShapes, Locations or any other record keeps the
        // strict bound OCCT's unchecked indexing needs.
        const bool trimBound = bytes[start] != '*' && value == 10'000'000
            && curveSection && trimmedRecord && (tokenInLine == 1 || tokenInLine == 2);
        const long long ceiling = markedRef && !trimBound ? length : looseCeiling;
        if (errno == ERANGE || value > ceiling) return false;
    }
    return true;
}

+ (nullable OCCTShape *)rawShapeFromSerialized:(NSData *)data {
    if (data.length == 0) return nil;
    if (!M3DPlausibleSectionCounts(data)) return nil;
    try {
        std::istringstream is(std::string((const char *)data.bytes, data.length));
        TopoDS_Shape shape;
        BRep_Builder builder;
        // Same hang/NaN guards as shapeFromSerialized:, but NO heal — a
        // capture replay must hand the op exactly what the failing op saw.
        M3DDeadlineProgress *deadline =
            new M3DDeadlineProgress(kM3DKernelDeadlineSeconds);
        Handle(Message_ProgressIndicator) progress(deadline);
        BRepTools::Read(shape, is, builder, progress->Start());
        if (deadline->Fired() || shape.IsNull()) return nil;
        if (!M3DFiniteBounds(shape)) return nil;
        OCCTShape *out = [OCCTShape new];
        out->_shape = shape;
        return out;
    } catch (...) {
        return nil;
    }
}

#if DEBUG
+ (NSInteger)debugLastTessellatedFaceCount {
    return (NSInteger)gM3DLastTessellatedFaces;
}

+ (nullable OCCTShape *)debugHealedShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return nil;
    try {
        const TopoDS_Shape healed = M3DHeal(shape->_shape);
        if (healed.IsNull()) return nil;
        OCCTShape *out = [OCCTShape new];
        out->_shape = healed;
        return out;
    } catch (...) {
        return nil;
    }
}

+ (NSInteger)debugFaceMeshCacheLastHits {
    long hits = 0, misses = 0;
    M3DFaceMeshGetLastStats(&hits, &misses);
    return (NSInteger)hits;
}

+ (NSInteger)debugFaceMeshCacheLastMisses {
    long hits = 0, misses = 0;
    M3DFaceMeshGetLastStats(&hits, &misses);
    return (NSInteger)misses;
}

+ (void)debugClearFaceMeshCache {
    M3DFaceMeshClearAll();
}

+ (NSInteger)debugTotalFaceCountOfShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return 0;
    TopTools_IndexedMapOfShape faceMap;
    TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
    return (NSInteger)faceMap.Extent();
}

+ (NSInteger)debugTriangulatedFaceCountOfShape:(OCCTShape *)shape {
    if (shape == nil || shape->_shape.IsNull()) return 0;
    TopTools_IndexedMapOfShape faceMap;
    TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
    NSInteger count = 0;
    for (Standard_Integer i = 1; i <= faceMap.Extent(); ++i) {
        TopLoc_Location loc;
        if (!BRep_Tool::Triangulation(TopoDS::Face(faceMap(i)), loc).IsNull()) {
            ++count;
        }
    }
    return count;
}

+ (NSString *)debugMeasureTessellationBreakdownOfShape:(OCCTShape *)shape
                                      linearDeflection:(double)linearDeflection
                                     angularDeflection:(double)angularDeflection {
    if (shape == nil || shape->_shape.IsNull()) return @"nil";
    try {
        TopTools_IndexedMapOfShape faceMap;
        TopExp::MapShapes(shape->_shape, TopAbs_FACE, faceMap);
        const Standard_Integer nFaces = faceMap.Extent();

        struct FaceSnap {
            const Poly_Triangulation *beforePtr;
            GeomAbs_SurfaceType stype;
        };
        std::vector<FaceSnap> snaps((size_t)nFaces);
        for (Standard_Integer i = 1; i <= nFaces; ++i) {
            const TopoDS_Face face = TopoDS::Face(faceMap(i));
            TopLoc_Location loc;
            Handle(Poly_Triangulation) tri = BRep_Tool::Triangulation(face, loc);
            snaps[(size_t)(i - 1)] = {
                tri.get(),
                BRepAdaptor_Surface(face, Standard_False).GetType()
            };
        }

        IMeshTools_Parameters params;
        params.Deflection = linearDeflection;
        params.Angle = angularDeflection;
        params.Relative = Standard_False;
        params.InParallel = Standard_True;

        const auto t0 = std::chrono::steady_clock::now();
        M3DPreMeshTori(shape->_shape, params, Message_ProgressRange());
        const auto t1 = std::chrono::steady_clock::now();
        BRepMesh_IncrementalMesh mesher(shape->_shape, params);
        const auto t2 = std::chrono::steady_clock::now();

        const double preToriMs = std::chrono::duration<double, std::milli>(t1 - t0).count();
        const double incMeshMs = std::chrono::duration<double, std::milli>(t2 - t1).count();

        auto typeBucket = [](GeomAbs_SurfaceType st) -> int {
            switch (st) {
                case GeomAbs_Plane: return 0;
                case GeomAbs_Cylinder: return 1;
                case GeomAbs_Torus: return 2;
                default: return 3;
            }
        };
        const char *typeNames[4] = {"Plane", "Cyl", "Torus", "Other"};

        int newCount = 0, newTris = 0, newTypes[4] = {0, 0, 0, 0};
        int remeshCount = 0, remeshTris = 0, remeshTypes[4] = {0, 0, 0, 0};
        int keptCount = 0, keptTris = 0;

        for (Standard_Integer i = 1; i <= nFaces; ++i) {
            const TopoDS_Face face = TopoDS::Face(faceMap(i));
            TopLoc_Location loc;
            Handle(Poly_Triangulation) afterTri = BRep_Tool::Triangulation(face, loc);
            const int nTris = afterTri.IsNull() ? 0 : afterTri->NbTriangles();
            const FaceSnap &snap = snaps[(size_t)(i - 1)];
            if (snap.beforePtr == nullptr) {
                ++newCount;
                newTris += nTris;
                ++newTypes[typeBucket(snap.stype)];
            } else if (afterTri.get() != snap.beforePtr) {
                ++remeshCount;
                remeshTris += nTris;
                ++remeshTypes[typeBucket(snap.stype)];
            } else {
                ++keptCount;
                keptTris += nTris;
            }
        }

        auto formatTypes = [&](const int counts[4]) -> std::string {
            std::string s;
            for (int k = 0; k < 4; ++k) {
                if (counts[k] == 0) continue;
                if (!s.empty()) s += ", ";
                s += std::to_string(counts[k]) + " " + typeNames[k];
            }
            return s.empty() ? "none" : s;
        };

        return [NSString stringWithFormat:
                @"preTori=%.2f ms, incMesh=%.2f ms | new=%d (%d tris: %s), remeshed=%d (%d tris: %s), kept=%d (%d tris)",
                preToriMs, incMeshMs,
                newCount, newTris, formatTypes(newTypes).c_str(),
                remeshCount, remeshTris, formatTypes(remeshTypes).c_str(),
                keptCount, keptTris];
    } catch (...) {
        return @"error";
    }
}

+ (void)debugSetBooleanUnmergedFallbackEnabled:(BOOL)enabled {
    gM3DBooleanUnmergedFallback = enabled;
}

+ (void)debugSetBooleanRunParallel:(BOOL)enabled {
    gM3DBooleanParallelMode.store(enabled ? 1 : 0, std::memory_order_relaxed);
}

+ (void)debugResetBooleanRunParallelToAuto {
    gM3DBooleanParallelMode.store(-1, std::memory_order_relaxed);
}

+ (void)debugSetBooleanUseOBB:(BOOL)enabled {
    gM3DBooleanOBB.store(enabled, std::memory_order_relaxed);
}

+ (void)debugSetBooleanValidCacheEnabled:(BOOL)enabled {
    gM3DBooleanValidCache = enabled;
}

+ (NSDictionary<NSString *, NSNumber *> *)debugBooleanPhaseTimings {
    NSArray *names = @[@"validateInputs", @"build", @"extract", @"copyUnify", @"validateResult", @"history"];
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (int p = 0; p < kBPCount; p++) {
        out[names[p]] = @(gM3DBoolPhaseNanos[p].load(std::memory_order_relaxed) / 1e6);
    }
    return out;
}

+ (void)debugResetBooleanPhaseTimings {
    for (int p = 0; p < kBPCount; p++) gM3DBoolPhaseNanos[p].store(0, std::memory_order_relaxed);
    gM3DBoolInputValidations.store(0, std::memory_order_relaxed);
}

+ (NSInteger)debugBooleanInputValidationCount {
    return (NSInteger)gM3DBoolInputValidations.load(std::memory_order_relaxed);
}

+ (NSInteger)debugNearestEdgeIndexCallCount {
    return (NSInteger)gM3DNearestEdgeIndexCalls.load(std::memory_order_relaxed);
}

+ (void)debugResetNearestEdgeIndexCallCount {
    gM3DNearestEdgeIndexCalls.store(0, std::memory_order_relaxed);
}

+ (void)debugSetOffsetLocalPrismEnabled:(BOOL)enabled {
    gM3DOffsetLocalPrismEnabled.store(enabled, std::memory_order_relaxed);
}

+ (NSInteger)debugOffsetLocalPrismHitCount {
    return (NSInteger)gM3DOffsetLocalPrismHits.load(std::memory_order_relaxed);
}

+ (void)debugResetOffsetLocalPrismHitCount {
    gM3DOffsetLocalPrismHits.store(0, std::memory_order_relaxed);
}

+ (void)debugSetOffsetPreferLocalIntersection:(BOOL)enabled {
    gM3DOffsetPreferLocalIntersection.store(enabled, std::memory_order_relaxed);
}

+ (void)debugSetSkipPreviewValidation:(BOOL)enabled {
    gM3DSkipPreviewValidation.store(enabled, std::memory_order_relaxed);
}

+ (NSInteger)debugValidationCallCount {
    return (NSInteger)gM3DValidationCallCount.load(std::memory_order_relaxed);
}

+ (void)debugResetValidationCallCount {
    gM3DValidationCallCount.store(0, std::memory_order_relaxed);
}

+ (NSDictionary<NSString *, NSNumber *> *)debugDragCacheStats {
    return @{
        @"boundsBuilds": @(gM3DDebugBoundsBuilds.load(std::memory_order_relaxed)),
        @"volumeBuilds": @(gM3DDebugVolumeBuilds.load(std::memory_order_relaxed)),
        @"edgeFacesBuilds": @(gM3DDebugEdgeFacesBuilds.load(std::memory_order_relaxed)),
        @"dragPlanBuilds": @(gM3DDebugDragPlanBuilds.load(std::memory_order_relaxed)),
    };
}

+ (void)debugResetDragCacheStats {
    gM3DDebugBoundsBuilds.store(0, std::memory_order_relaxed);
    gM3DDebugVolumeBuilds.store(0, std::memory_order_relaxed);
    gM3DDebugEdgeFacesBuilds.store(0, std::memory_order_relaxed);
    gM3DDebugDragPlanBuilds.store(0, std::memory_order_relaxed);
}

+ (nullable OCCTShape *)debugInvalidOpenBoxWithSize:(double)size {
    if (size <= 0) return nil;
    try {
        BRepPrimAPI_MakeBox box(size, size, size);
        BRep_Builder builder;
        TopoDS_Shell shell;
        builder.MakeShell(shell);
        bool dropped = false;
        for (TopExp_Explorer ex(box.Shape(), TopAbs_FACE); ex.More(); ex.Next()) {
            if (!dropped) { dropped = true; continue; }  // leave one face out
            builder.Add(shell, ex.Current());
        }
        TopoDS_Solid solid;
        builder.MakeSolid(solid);
        builder.Add(solid, shell);
        OCCTShape *out = [OCCTShape new];
        out->_shape = solid;
        return out;
    } catch (...) {
        return nil;
    }
}
#endif


@end
