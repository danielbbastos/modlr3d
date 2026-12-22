//
//  ShapeAncestry.swift
//  modlr3d — kernel-history ancestry (docs/TOPO_NAMING_HISTORY_DESIGN.md
//  step 1)
//
//  Typed Swift face of `OCCTShapeHistory`: which input sub-shape each result
//  face came from, per OCCT's own Modified()/Generated() history. This is
//  the raw material element naming will consume — no naming decisions are
//  made here, and nothing consumes it in production yet.
//

import Foundation

/// Per-face ancestry of one kernel op's result.
nonisolated struct ShapeAncestry: Sendable, Equatable {

    nonisolated enum Relation: Int32, Sendable {
        /// The input face reaches the result untouched (same TShape).
        case same = 0
        case modified = 1
        case generated = 2
    }

    nonisolated enum InputKind: Int32, Sendable {
        case face = 0
        case edge = 1
    }

    /// One history edge. `resultFace` is 1-based into the result's indexed
    /// face map — the same numbering `renderMeshFaceChannel` and the health
    /// report use. `inputSubshape` is 1-based into input `inputOrdinal`'s
    /// map of `inputKind`, over the operand as the kernel consumed it.
    nonisolated struct Row: Sendable, Equatable {
        let resultFace: Int
        let inputOrdinal: Int
        let inputKind: InputKind
        let inputSubshape: Int
        let relation: Relation
    }

    let rows: [Row]
    /// A post-history heal rebuilt the result: surviving rows are valid, but
    /// some faces may have lost their ancestry. Absence of rows for a face
    /// always means "history doesn't know" — signatures stay the fallback.
    let truncatedByHeal: Bool

    /// Direct construction, for tests and future non-bridge derivations.
    init(rows: [Row], truncatedByHeal: Bool = false) {
        self.rows = rows
        self.truncatedByHeal = truncatedByHeal
    }

    init(_ history: OCCTShapeHistory) {
        truncatedByHeal = history.truncatedByHeal
        let values: [Int32] = history.rows.withUnsafeBytes {
            Array($0.bindMemory(to: Int32.self))
        }
        var rows: [Row] = []
        rows.reserveCapacity(values.count / 5)
        for base in stride(from: 0, to: (values.count / 5) * 5, by: 5) {
            guard let kind = InputKind(rawValue: values[base + 2]),
                  let relation = Relation(rawValue: values[base + 4]) else { continue }
            rows.append(Row(resultFace: Int(values[base]),
                            inputOrdinal: Int(values[base + 1]),
                            inputKind: kind,
                            inputSubshape: Int(values[base + 3]),
                            relation: relation))
        }
        self.rows = rows
    }

    /// All history edges landing on one result face (1-based).
    func ancestors(ofResultFace face: Int) -> [Row] {
        rows.filter { $0.resultFace == face }
    }

    /// The result faces that carry no ancestry at all — the honest holes a
    /// consumer must resolve by signature instead.
    func unknownFaces(resultFaceCount: Int) -> [Int] {
        let known = Set(rows.map(\.resultFace))
        return (1...max(1, resultFaceCount)).filter { !known.contains($0) }
    }
}

nonisolated extension OCCTKernel {

    /// `extrudeShape` that also reports each result face's ancestry.
    /// Extrude convention (see `OCCTBridge.h`): `inputOrdinal` = loop
    /// (0 outer, 1…N holes); walls are `(.edge, wireEdgeOrdinal, .generated)`,
    /// caps `(.face, 1 = start / 2 = end, .modified)`.
    static func extrudeShapeWithAncestry(
        outerLoop: [SIMD2<Double>], outerConic: ConicSpec? = nil,
        holes: [ExtrudeHole], zMin: Double, zMax: Double,
        origin: SIMD3<Double>, xAxis: SIMD3<Double>,
        yAxis: SIMD3<Double>, normal: SIMD3<Double>,
        outerSegments: [Profile.Segment] = []
    ) -> (handle: BRepHandle, ancestry: ShapeAncestry)? {
        let history = OCCTShapeHistory()
        guard let handle = extrudeShape(
            outerLoop: outerLoop, outerConic: outerConic, holes: holes,
            zMin: zMin, zMax: zMax, origin: origin, xAxis: xAxis,
            yAxis: yAxis, normal: normal, outerSegments: outerSegments,
            history: history) else { return nil }
        return (handle, ShapeAncestry(history))
    }

    /// `composedBooleanResult` that also reports ancestry — the feature
    /// replay's entry point (step 3). Same nil/failure semantics: nil means
    /// OCCT DECLINED (mesh-only operand), and the Euclid fallback then owns
    /// the result with no names. Input sub-shape indices are over the
    /// TRANSFORMED operands, whose indexed-map order matches the body-local
    /// shapes (the placing transform copies structure in order), so a
    /// body's own kernel-face name map keys still apply.
    static func composedBooleanResultWithAncestry(
        _ kind: BooleanKind, target: Body, tool: Body
    ) -> Result<(outcome: BooleanOutcome, ancestry: ShapeAncestry), OCCTOpError>? {
        guard useOCCTAsSourceOfTruth,
              let a0 = target.brep, let b0 = tool.brep,
              let a = transformed(a0, by: target.transform),
              let b = transformed(b0, by: tool.transform)
        else { return nil }
        return booleanResultWithAncestry(a, b, op: booleanOp(kind))
    }

    /// Multi-tool variant of `composedBooleanResultWithAncestry` for union and
    /// subtract. Returns nil (so the caller falls back to the per-tool loop)
    /// when `kind` is `.intersect`, `tools` is empty, or any operand lacks an
    /// analytic B-rep.
    static func composedBooleanResultWithAncestry(
        _ kind: BooleanKind, target: Body, tools: [Body]
    ) -> Result<(outcome: BooleanOutcome, ancestry: ShapeAncestry), OCCTOpError>? {
        guard useOCCTAsSourceOfTruth,
              kind == .union || kind == .subtract,
              !tools.isEmpty,
              let a0 = target.brep,
              let a = transformed(a0, by: target.transform)
        else { return nil }
        var transformedTools: [BRepHandle] = []
        transformedTools.reserveCapacity(tools.count)
        for tool in tools {
            guard let b0 = tool.brep,
                  let b = transformed(b0, by: tool.transform)
            else { return nil }
            transformedTools.append(b)
        }
        return booleanResultWithAncestry(a, transformedTools, op: booleanOp(kind))
    }

    // MARK: Modifier-op ancestry (step 5) — the ops that used to erase names

    /// Identity-addressed fillet that also reports ancestry: untouched faces
    /// `same`, resized faces `modified`, and each blend face `generated`
    /// from its crease's edge index.
    static func filletResultWithAncestry(
        _ handle: BRepHandle, edgeIndices: [Int], radius: Double
    ) -> Result<(handle: BRepHandle, ancestry: ShapeAncestry), OCCTOpError> {
        guard !edgeIndices.isEmpty, radius > 0 else {
            return .failure(.kernelRefused(L("nothing to fillet")))
        }
        let status = OCCTOpStatus()
        let history = OCCTShapeHistory()
        guard let shape = OCCTBridge.filletedShape(
            handle.shape, edgeIndices: packIndices(edgeIndices),
            radius: radius, status: status, history: history) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "fillet", inputs: [("shape", handle)],
                params: ["radius": radius, "edgeIndices": edgeIndices],
                error: error)
            return .failure(error)
        }
        return .success((BRepHandle(shape), ShapeAncestry(history)))
    }

    static func chamferResultWithAncestry(
        _ handle: BRepHandle, edgeIndices: [Int], distance: Double
    ) -> Result<(handle: BRepHandle, ancestry: ShapeAncestry), OCCTOpError> {
        guard !edgeIndices.isEmpty, distance > 0 else {
            return .failure(.kernelRefused(L("nothing to chamfer")))
        }
        let status = OCCTOpStatus()
        let history = OCCTShapeHistory()
        guard let shape = OCCTBridge.chamferedShape(
            handle.shape, edgeIndices: packIndices(edgeIndices),
            distance: distance, status: status, history: history) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "chamfer", inputs: [("shape", handle)],
                params: ["distance": distance, "edgeIndices": edgeIndices],
                error: error)
            return .failure(error)
        }
        return .success((BRepHandle(shape), ShapeAncestry(history)))
    }

    static func shellResultWithAncestry(
        _ handle: BRepHandle, openingAt points: [SIMD3<Double>],
        thickness: Double, tolerance: Double, corner: ShellCorner = .round
    ) -> Result<(handle: BRepHandle, ancestry: ShapeAncestry), OCCTOpError> {
        guard abs(thickness) > 0 else {  // signed: negative grows outward
            return .failure(.kernelRefused(L("thickness must be non-zero")))
        }
        let status = OCCTOpStatus()
        let history = OCCTShapeHistory()
        guard let shape = OCCTBridge.shelledShape(
            handle.shape, atWorldPoints: pack(points),
            thickness: thickness, tolerance: tolerance,
            sharpCorners: corner == .sharp,
            status: status, history: history) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "shell", inputs: [("shape", handle)],
                params: ["thickness": thickness, "tolerance": tolerance,
                         "sharpCorners": corner == .sharp,
                         "points": points.map { [$0.x, $0.y, $0.z] }],
                error: error)
            return .failure(error)
        }
        return .success((BRepHandle(shape), ShapeAncestry(history)))
    }

    static func removingFacesResultWithAncestry(
        _ handle: BRepHandle, at points: [SIMD3<Double>], tolerance: Double
    ) -> Result<(handle: BRepHandle, ancestry: ShapeAncestry), OCCTOpError> {
        guard !points.isEmpty else {
            return .failure(.noTargetMatched(L("no face was picked")))
        }
        let status = OCCTOpStatus()
        let history = OCCTShapeHistory()
        guard let shape = OCCTBridge.defeaturedShape(
            handle.shape, atWorldPoints: pack(points),
            tolerance: tolerance, status: status, history: history) else {
            let error = OCCTOpError(status)
            KernelCapture.recordFailure(
                op: "removeFaces", inputs: [("shape", handle)],
                params: ["tolerance": tolerance,
                         "points": points.map { [$0.x, $0.y, $0.z] }],
                error: error)
            return .failure(error)
        }
        return .success((BRepHandle(shape), ShapeAncestry(history)))
    }

    /// Offset Face (spec §4.2): move the faces nearest `points` — plus
    /// their tangent chain when `includeTangent` — `distance` along their
    /// outward normals; the neighbours extend or trim to meet them, no
    /// Boolean. Positive adds material. Offset faces report `modified`.
    static func offsetFacesResultWithAncestry(
        _ handle: BRepHandle, at points: [SIMD3<Double>], distance: Double,
        tolerance: Double, includeTangent: Bool = true, capturingFailure: Bool = true,
        deadlineSeconds: Double = 0
    ) -> Result<(handle: BRepHandle, ancestry: ShapeAncestry), OCCTOpError> {
        guard !points.isEmpty else {
            return .failure(.noTargetMatched(L("no face was picked")))
        }
        let status = OCCTOpStatus()
        let history = OCCTShapeHistory()
        guard let shape = OCCTBridge.offsetFaces(
            of: handle.shape, atWorldPoints: pack(points), distance: distance,
            tolerance: tolerance, includeTangent: includeTangent,
            deadlineSeconds: deadlineSeconds, status: status, history: history) else {
            let error = OCCTOpError(status)
            guard capturingFailure else { return .failure(error) }
            KernelCapture.recordFailure(
                op: "offsetFaces", inputs: [("shape", handle)],
                params: ["distance": distance, "tolerance": tolerance,
                         "includeTangent": includeTangent,
                         "points": points.map { [$0.x, $0.y, $0.z] }],
                error: error)
            return .failure(error)
        }
        return .success((BRepHandle(shape), ShapeAncestry(history)))
    }

    /// `offsetFacesResultWithAncestry` without the ancestry — the live
    /// preview's call. A drag refuses many frames in a row on its way past a
    /// value OCCT cannot reach: `capturingFailure: false` keeps those out of
    /// the capture log (the commit still records its own failure).
    static func offsetFacesResult(
        _ handle: BRepHandle, at points: [SIMD3<Double>], distance: Double,
        tolerance: Double, includeTangent: Bool = true, capturingFailure: Bool = true,
        deadlineSeconds: Double = 0
    ) -> Result<BRepHandle, OCCTOpError> {
        offsetFacesResultWithAncestry(handle, at: points, distance: distance,
                                      tolerance: tolerance, includeTangent: includeTangent,
                                      capturingFailure: capturingFailure,
                                      deadlineSeconds: deadlineSeconds)
            .map(\.handle)
    }

    /// The blend (fillet) radius of the face nearest `point`, or nil when it
    /// is not a blend — what makes a tapped round open Offset Face in Radius.
    static func blendRadius(_ handle: BRepHandle, at point: SIMD3<Double>,
                            tolerance: Double) -> Double? {
        let r = OCCTBridge.blendRadius(of: handle.shape, atWorldPoint: pack([point]),
                                       tolerance: tolerance)
        return r > 0 ? r : nil
    }

    /// The centre line of the cylindrical round nearest `point`, from where
    /// the round starts to where it stops; nil when that face is not one.
    static func blendAxis(_ handle: BRepHandle, at point: SIMD3<Double>,
                          tolerance: Double) -> (start: SIMD3<Double>, end: SIMD3<Double>)? {
        guard let data = OCCTBridge.blendAxis(of: handle.shape, atWorldPoint: pack([point]),
                                              tolerance: tolerance),
              data.count == 6 * MemoryLayout<Double>.size else { return nil }
        let v = data.withUnsafeBytes { Array($0.bindMemory(to: Double.self)) }
        return (SIMD3(v[0], v[1], v[2]), SIMD3(v[3], v[4], v[5]))
    }

    /// Offset Face's Radius / Diameter on a blend: re-make the rounds nearest
    /// `points` (and every round of the same radius tangent to them) at
    /// `radius`, still tangent to the faces they round. No ancestry: the
    /// rounds are removed and made again.
    static func reblendResult(
        _ handle: BRepHandle, at points: [SIMD3<Double>], radius: Double,
        tolerance: Double, capturingFailure: Bool = true, deadlineSeconds: Double = 0
    ) -> Result<BRepHandle, OCCTOpError> {
        guard !points.isEmpty else {
            return .failure(.noTargetMatched(L("no face was picked")))
        }
        let status = OCCTOpStatus()
        guard let shape = OCCTBridge.reblendedShape(
            handle.shape, atWorldPoints: pack(points), radius: radius,
            tolerance: tolerance, deadlineSeconds: deadlineSeconds, status: status) else {
            let error = OCCTOpError(status)
            if capturingFailure {
                KernelCapture.recordFailure(
                    op: "reblend", inputs: [("shape", handle)],
                    params: ["radius": radius, "tolerance": tolerance,
                             "points": points.map { [$0.x, $0.y, $0.z] }],
                    error: error)
            }
            return .failure(error)
        }
        return .success(BRepHandle(shape))
    }

    /// How many kernel faces an Offset Face at `points` would move: the
    /// picks plus their tangent chain. Zero when nothing matched.
    static func offsetFaceCount(
        _ handle: BRepHandle, at points: [SIMD3<Double>], tolerance: Double,
        includeTangent: Bool = true
    ) -> Int {
        OCCTBridge.offsetFaceIndices(
            of: handle.shape, atWorldPoints: pack(points), tolerance: tolerance,
            includeTangent: includeTangent).count / MemoryLayout<Int32>.size
    }

    /// `booleanResult` that also reports each result face's kernel-history
    /// ancestry (input ordinal 0 = `a`, 1 = `b`). Identical geometry to
    /// `booleanResult` for identical inputs — ancestry is observation only.
    static func booleanResultWithAncestry(_ a: BRepHandle, _ b: BRepHandle, op: Int)
        -> Result<(outcome: BooleanOutcome, ancestry: ShapeAncestry), OCCTOpError> {
        booleanResultWithAncestry(a, [b], op: op)
    }

    /// Multi-tool `booleanResultWithAncestry` (input ordinal 0 = `a`,
    /// 1..N = `tools[0..N-1]`).
    static func booleanResultWithAncestry(_ a: BRepHandle, _ tools: [BRepHandle], op: Int)
        -> Result<(outcome: BooleanOutcome, ancestry: ShapeAncestry), OCCTOpError> {
        let status = OCCTOpStatus()
        let history = OCCTShapeHistory()
        guard let shape = OCCTBridge.boolean(of: a.shape,
                                             with: tools.map(\.shape),
                                             op: op, status: status,
                                             history: history) else {
            let error = OCCTOpError(status)
            var inputs: [(String, BRepHandle)] = [("a", a)]
            for (i, t) in tools.enumerated() {
                inputs.append((tools.count == 1 ? "b" : "b\(i)", t))
            }
            KernelCapture.recordFailure(op: "boolean",
                                        inputs: inputs,
                                        params: ["op": op], error: error)
            return .failure(error)
        }
        let solids = status.code == .multiSolid ? status.solidCount : 1
        return .success((BooleanOutcome(handle: BRepHandle(shape),
                                        solidCount: solids),
                         ShapeAncestry(history)))
    }
}

nonisolated extension OCCTKernel {
    /// Offset Face on ONE flat face, checked against what moving that face
    /// can do: its volume change stays within a few times area × distance
    /// (neighbours that lean in or out make it more or less than exactly
    /// that). BRepOffset can follow tangent rounds from a small face across
    /// the whole part and offset every face — the armrest lid's 6 mm² strip
    /// end grew the body 2 mm on all sides, 2026-12-09 — or move a larger
    /// coplanar face. Then the face is moved with the push/pull kernel
    /// instead (a refusal stays a refusal: past the limit is past it): the face moves along its normal, a round
    /// along its edge goes with it, and the neighbours follow.
    /// A nil `flat` (a curved face, several faces) is the plain offset.
    static func checkedOffsetFacesResultWithAncestry(
        _ handle: BRepHandle, at points: [SIMD3<Double>], distance: Double,
        tolerance: Double, flat: PlanarFace?, render: RenderMesh,
        capturingFailure: Bool = true, deadlineSeconds: Double = 0
    ) -> Result<(handle: BRepHandle, ancestry: ShapeAncestry), OCCTOpError> {
        let offset = offsetFacesResultWithAncestry(
            handle, at: points, distance: distance, tolerance: tolerance,
            capturingFailure: capturingFailure, deadlineSeconds: deadlineSeconds)
        guard let flat else { return offset }
        if case let .success(built) = offset,
           offsetMovedOnlyTheFace(before: handle, after: built.handle, face: flat,
                                  render: render, distance: distance) {
            return offset
        }
        // BRepOffset either moved the whole body or threw (on a part whose
        // rounds chain all the way round it, it gives up past ~2 mm). Moving
        // the one face is what was asked: push/pull does that, and its result
        // must pass the same check, so a cut past the far side stays refused.
        guard case let .success(pushed) = pushPullResult(handle, face: flat, render: render,
                                                         distance: distance),
              volume(pushed) > 0,
              offsetMovedOnlyTheFace(before: handle, after: pushed, face: flat,
                                     render: render, distance: distance)
        else { return offset }
        // Push/pull keeps no kernel history: empty rows tell the replay to
        // carry names forward geometrically instead (FeatureGraph offsetFace).
        return .success((pushed, ShapeAncestry(rows: [])))
    }

    static func checkedOffsetFacesResult(
        with plan: OffsetFacePlan, source: BRepHandle, distance: Double,
        flat: PlanarFace?, render: RenderMesh, cachingRoundStrip: Bool,
        capturingFailure: Bool = true, deadlineSeconds: Double = 0
    ) -> Result<BRepHandle, OCCTOpError> {
        let offset = offsetFacesResult(
            with: plan, source: source, distance: distance,
            capturingFailure: capturingFailure, deadlineSeconds: deadlineSeconds)
        guard let flat else { return offset }
        if case let .success(built) = offset,
           offsetMovedOnlyTheFace(before: source, after: built, face: flat,
                                  render: render, distance: distance) {
            return offset
        }
        guard case let .success(pushed) = pushPullResult(source, face: flat, render: render,
                                                         distance: distance,
                                                         cachingRoundStrip: cachingRoundStrip),
              volume(pushed) > 0,
              offsetMovedOnlyTheFace(before: source, after: pushed, face: flat,
                                     render: render, distance: distance)
        else { return offset }
        return .success(pushed)
    }

    /// True when `after` differs from `before` by what moving `face`
    /// `distance` along its normal can account for: the right sign, and
    /// between a quarter and four times area × |distance|.
    static func offsetMovedOnlyTheFace(
        before: BRepHandle, after: BRepHandle, face: PlanarFace, render: RenderMesh,
        distance: Double
    ) -> Bool {
        let area = MeasureKit.faceArea(render, triangles: face.triangles)
        guard area > 1e-9 else { return true }
        let change = volume(after) - volume(before)
        let expected = area * abs(distance)
        return change * distance > 0
            && abs(change) >= expected * 0.25 && abs(change) <= expected * 4
    }
}
