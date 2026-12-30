//
//  AgentBridge.swift
//  modlr3d
//
//  The main-actor half of the DEBUG-only agent bridge.
//
//  This is the piece that was structurally missing. `AgentServer` is
//  deliberately `nonisolated` and runs on its own `DispatchQueue` (it must be:
//  the project builds with `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, and a
//  listener cannot live on the main actor). `EditorViewModel` is `@MainActor`
//  and is created per-document by a SwiftUI view. So the socket had no way to
//  reach the editor, and no reference to it if it had.
//
//  `AgentBridge` is that reference plus the hop. It holds the live view model
//  WEAKLY — the editor's lifetime belongs to `EditorView`, and a debug channel
//  must never be the thing keeping a closed document alive.
//
//  When no document is open (project gallery on screen) the editor routes
//  answer 409 `no_document`. That is a real, actionable state an agent should
//  see and recover from by opening a project, not a hang or an empty success.
//


import Foundation

// MARK: - Attachment flag, readable off the main actor

/// Whether a document is open, in a form `/v1/health` can read from the
/// listener queue.
///
/// `/v1/health` must answer even when the main actor is busy — a liveness probe
/// that blocks behind a wedged UI is worse than no probe, because it reports
/// the one condition it exists to detect as a timeout. So the flag is mirrored
/// out here under a lock rather than read from `AgentBridge` directly.
nonisolated enum AgentAttachment {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var attached = false

    static var isAttached: Bool {
        lock.lock(); defer { lock.unlock() }
        return attached
    }

    static func set(_ value: Bool) {
        lock.lock(); attached = value; lock.unlock()
    }
}

// MARK: - The bridge

@MainActor
final class AgentBridge {
    static let shared = AgentBridge()
    private init() {}

    /// Weak on purpose — see the file header.
    private weak var viewModel: EditorViewModel?
    private var documentName: String?

    /// Called from `EditorView`'s `.task`, right after the view model is built.
    func register(_ viewModel: EditorViewModel, documentName: String) {
        self.viewModel = viewModel
        self.documentName = documentName
        AgentAttachment.set(true)
        NSLog("[agent] editor attached: \(documentName)")
    }

    /// Called from `EditorView`'s `.onDisappear`. Guarded on identity so a
    /// fast document switch (new editor registers before the old one tears
    /// down) cannot detach the newcomer.
    func unregister(_ viewModel: EditorViewModel) {
        guard self.viewModel === viewModel else { return }
        self.viewModel = nil
        self.documentName = nil
        AgentAttachment.set(false)
        NSLog("[agent] editor detached")
    }

    // MARK: The command list

    /// `GET /v1/commands`: the catalog, and with a design open, which of
    /// them can run right now and what stops the rest.
    func commandsResponse() -> AgentResponse {
        guard let viewModel else { return AgentRouter.commandsResponse() }
        let context = viewModel.commandContext
        return AgentRouter.commandsResponse { CommandAvailability.blocker(for: $0, in: context) }
    }

    // MARK: Serving the editor routes

    /// One request at a time: a second HTTP call waits here until the
    /// first has answered, so two never interleave around a rebuild. Calls
    /// run in arrival order: a finishing call hands the slot straight to the
    /// oldest waiter (`handling` stays true), so a newcomer cannot slip in.
    private var handling = false
    private var handleWaiters: [CheckedContinuation<Void, Never>] = []

    func handle(_ route: AgentRoute) async -> AgentResponse {
        if handling {
            await withCheckedContinuation { handleWaiters.append($0) }
        } else {
            handling = true
        }
        defer {
            if handleWaiters.isEmpty {
                handling = false
            } else {
                handleWaiters.removeFirst().resume()
            }
        }
        // Rebuilds the person (or an earlier call) started land first, so the
        // reply describes the document as it is after them.
        if let session = viewModel?.session {
            await session.rebuildsSettled()
            await session.evalErrorsSettled()
        }
        return await handleNow(route)
    }

    nonisolated static let blockedCommandIDs: Set<String> = [
        "app.commandSearch",
        "app.commandSearchAlt",
    ]

    /// Commands that only open an interactive launcher panel waiting for
    /// keyboard input and must not be triggered through the agent channel.
    nonisolated static func blockedCommandResponse(for id: String) -> AgentResponse? {
        guard blockedCommandIDs.contains(id) else { return nil }
        return .failure(400, "Bad Request", error: "blocked_command",
                        message: "'\(id)' opens an interactive UI panel and cannot run via the agent channel. Call GET /v1/commands for runnable commands.")
    }

    private func handleNow(_ route: AgentRoute) async -> AgentResponse {
        guard let viewModel else {
            return .failure(409, "Conflict", error: "no_document",
                            message: "No document is open — the project gallery is on screen. "
                                   + "Open or create a project first (launch with M3D_FRESH=1 to start in a new one).")
        }

        // The device's own routes (its screen, its files, its SpaceMouse):
        // `AgentBridgeDevice.swift` here, `AgentHost.swift` in the web engine.
        if let reply = handleDeviceRoute(route, on: viewModel) { return reply }

        switch route {
        case .state:
            return .ok(snapshot(of: viewModel))

        case .runCommand(let id):
            if let blocked = Self.blockedCommandResponse(for: id) {
                return blocked
            }
            // The router already separated "unknown id" and "no entry point",
            // so a false here means exactly one thing: the editor is in a state
            // where this command does not apply. Say which state.
            // What is missing is read BEFORE running: afterwards the state has moved.
            let blocker = viewModel.commandBlocker(id)
            let ran = viewModel.runCommand(id)
            // A command may queue a rebuild (undo behind one, a tool commit):
            // the reply carries the state after it lands.
            await viewModel.session.rebuildsSettled()
            await viewModel.session.evalErrorsSettled()
            var payload = snapshot(of: viewModel)
            payload["id"] = id
            payload["ran"] = ran
            if !ran {
                payload["reason"] = "not_applicable"
                if let blocker {
                    payload["blocker"] = blocker.code
                    payload["message"] = "'\(id)' cannot run now. \(blocker.message)"
                } else {
                    payload["message"] = "'\(id)' does not apply in mode '\(Self.modeName(viewModel.mode))' "
                        + "with \(viewModel.selection.count) selected. The same guard would have disabled its palette button."
                }
            }
            #if DEBUG
            // The rules in CommandAvailability restate runCommand's guards; a
            // disagreement means one of the two has moved on its own.
            if ran, let blocker { NSLog("[agent] '\(id)' ran although the rules said: \(blocker.code)") }
            #endif
            return .ok(payload)

        case .exec(let op):
            return await execute(op, on: viewModel)

        case let .check(bodyID, runBOPCheck):
            return check(bodyID: bodyID, runBOPCheck: runBOPCheck, on: viewModel)

        case let .edges(bodyID):
            return listEdges(bodyID: bodyID, on: viewModel)

        case let .faces(bodyID):
            return listFaces(bodyID: bodyID, on: viewModel)

        case let .measure(items, deltas):
            return measure(items, deltas: deltas, on: viewModel)

        case .sketches:
            return listSketches(on: viewModel)

        case let .export(format, bodyIDs, zUp, materialLibrary):
            return export(format, bodyIDs: bodyIDs, zUp: zUp, materialLibrary: materialLibrary, from: viewModel)

        case let .project(points):
            // Screen points in the viewport's coordinate space (pt, full-bleed
            // Metal view = the touch space); null where a point is behind the
            // camera or the camera is not available.
            let projected: [Any] = points.map { p -> Any in
                guard let s = viewModel.cameraControl?.worldToScreenPoint(p) else { return NSNull() }
                return ["x": Double(s.x), "y": Double(s.y)]
            }
            return .ok(["points": projected, "count": projected.count])

        case let .section(bodyID, origin, normal, xAxisHint, deflection):
            return section(bodyID: bodyID, origin: origin, normal: normal,
                           xAxisHint: xAxisHint, deflection: deflection, on: viewModel)

        case let .accuracy(query):
            switch accuracyReport(query, on: viewModel) {
            case .report(let report):
                guard let object = jsonObject(report.wire) as? [String: Any] else {
                    return .failure(500, "Internal Server Error", error: "encoding_failed",
                                    message: "The accuracy report could not be encoded.")
                }
                return .ok(object)
            case .refused(let reply): return reply
            }

        default:
            // Routes that never need the editor are answered before this call.
            return .failure(500, "Internal Server Error", error: "misrouted",
                            message: "Route did not need the editor.")
        }
    }


    // MARK: - Exec

    /// Run one parameterized operation. See `AgentExec.swift` for why this goes
    /// to `DocumentCommand`/`FeatureKind` rather than puppeting the interactive
    /// tools: an exec'd model has to be the same model a person would have built.
    ///
    /// UNDO: every exec reports `undoSteps`, how many undos revert it. A
    /// feature exec is ONE step, built or not (`record(_:on:)`).
    private func execute(_ op: AgentExecOp, on viewModel: EditorViewModel) async -> AgentResponse {
        let session = viewModel.session

        switch op {

        case let .importFile(path, fileName, unitScale):
            let url = URL(fileURLWithPath: path)
            guard let data = try? Data(contentsOf: url) else {
                return .failure(404, "Not Found", error: "unreadable_path",
                                message: "Could not read \(path).")
            }
            let name = fileName ?? url.lastPathComponent
            // Route by extension exactly as the Import menu does
            // (`EditorView`): STEP and IGES keep their B-rep, a FreeCAD document
            // its bodies, DXF lands in the ground sketch, everything else is
            // a mesh. The FILE's extension decides,
            // so a `fileName` label never changes which parser runs. Until
            // 2026-10-21 everything went to the mesh importer, which refused
            // STEP and DXF as "unsupported" — the whole CAD test pack
            // (docs/qa/cad-test-pack) was unreachable from an agent.
            let ext = url.pathExtension.lowercased()
            let before = Set(session.document.bodies.map(\.id))
            let sketchesBefore = Dictionary(uniqueKeysWithValues:
                session.document.sketches.map { ($0.id, $0.entities.count) })
            viewModel.errorMessage = nil
            switch ext {
            case "step", "stp":
                viewModel.importSTEP(data: data, fileName: name)
            case "iges", "igs":
                viewModel.importSTEP(data: data, fileName: name, format: .iges)
            case "fcstd":
                viewModel.importFreeCAD(data: data, fileName: name)
            case "dxf":
                viewModel.importDXF(data: data, fileName: name)
            default:
                // A loose .obj/.gltf/.blend needs the files beside it; the
                // host directory is readable here, so hand them over.
                let loose = ["obj", "gltf", "blend"].contains(ext)
                viewModel.importMesh(data: data, fileName: name,
                                     siblings: loose ? MeshImportKit.folderSiblings(of: url) : [:],
                                     unitScale: unitScale)
            }
            if let message = viewModel.errorMessage {
                return .failure(422, "Unprocessable Entity", error: "import_failed", message: message)
            }
            let added = session.document.bodies.filter { !before.contains($0.id) }
            var reply: [String: Any] = [
                "format": ext,
                "bodyIDs": added.map { $0.id.raw.uuidString },
                "names": added.map(\.name),
                "analytic": added.filter { $0.brep != nil }.count,
                "textured": added.filter { $0.material?.baseColorTexture != nil }.count,
                "triangles": added.reduce(0) { $0 + $1.render.indices.count / 3 },
                "undoSteps": 1]
            // A DXF grows a sketch rather than adding bodies: say which and
            // by how much, so a caller can verify the entities landed.
            let grown: [[String: Any]] = session.document.sketches.compactMap { sketch in
                let had = sketchesBefore[sketch.id] ?? 0
                guard sketch.entities.count > had else { return nil }
                return ["sketchID": sketch.id.raw.uuidString, "name": sketch.name,
                        "entitiesAdded": sketch.entities.count - had]
            }
            if !grown.isEmpty { reply["sketches"] = grown }
            // "Imported 3 of 4 solids" is a notice, not an error — surface it,
            // or a partial import reads as a clean success.
            if let notice = viewModel.notice { reply["notice"] = notice }
            // The STEP read's own ledger, so a caller can tell a file of
            // declared solids from one that was stitched, kept as sheets or
            // partly dropped without parsing the notice.
            if ["step", "stp", "iges", "igs"].contains(ext), let read = viewModel.lastSTEPReadSummary {
                reply["step"] = ["solids": read.solids, "sewnSolids": read.sewnSolids,
                                 "openShells": read.openShells, "freeFaces": read.freeFaces,
                                 "dropped": read.dropped]
            }
            return await execOK(viewModel, reply)

        case let .createSketch(given, plane):
            let name = given ?? session.document.uniqueSketchName()
            let sketch = Sketch(name: name, plane: plane)
            session.perform(AddSketchCommand(sketch: sketch, title: "Add \(name)"))
            return await execOK(viewModel, ["sketchID": sketch.id.raw.uuidString,
                                      "name": name, "undoSteps": 1])

        case let .addEntities(sketchID, entities, constructionIndices):
            guard session.document.sketches.contains(where: { $0.id == sketchID }) else {
                return execMissing("sketch", sketchID.raw.uuidString)
            }
            // `AddSketchEntitiesCommand` flags the WHOLE batch construction or
            // not, so a mixed batch has to be two commands. Split rather than
            // refuse: a revolve axis is a construction line living in the same
            // sketch as the profile it spins, which is the common case, not an
            // exotic one.
            let normal = entities.enumerated().filter { !constructionIndices.contains($0.offset) }.map(\.element)
            let construction = entities.enumerated().filter { constructionIndices.contains($0.offset) }.map(\.element)
            var steps = 0
            if !normal.isEmpty {
                session.perform(AddSketchEntitiesCommand(sketchID: sketchID, entities: normal))
                steps += 1
            }
            if !construction.isEmpty {
                session.perform(AddSketchEntitiesCommand(
                    sketchID: sketchID, entities: construction, asConstruction: true))
                steps += 1
            }
            await session.rebuildForSketchChange(sketchID).landed()
            return await execOK(viewModel, [
                "sketchID": sketchID.raw.uuidString,
                "entityIDs": entities.map { $0.id.uuidString },
                "constructionCount": construction.count,
                "undoSteps": steps,
            ])

        case let .extrude(sketchID, seed, requested, symmetric, taperDegrees, booleanOp, targets, end):
            guard let sketch = session.document.sketches.first(where: { $0.id == sketchID }) else {
                return execMissing("sketch", sketchID.raw.uuidString)
            }
            if let bad = missingBody(targets, session) { return bad }
            let intent = BooleanIntent(op: booleanOp, resolvedTargets: targets.map { bodyRef($0, session) })
            // An end condition resolves to the distance it stands for, from
            // the boolean's targets (or every body when there are none),
            // along the plane normal in the requested sign's direction.
            var distance = requested
            if let end {
                let candidates = targets.isEmpty
                    ? session.document.bodies
                    : session.document.bodies.filter { targets.contains($0.id) }
                let direction = requested >= 0 ? sketch.plane.normal : -sketch.plane.normal
                guard let resolved = ExtrudeEndKit.resolve(end, plane: sketch.plane, seed: seed,
                                                           direction: direction, symmetric: symmetric,
                                                           bodies: candidates) else {
                    return .failure(422, "Unprocessable Entity", error: "no_end_found",
                                    message: "\"end\": \(end.rawValue) found no face ahead of the profile "
                                           + "along the plane normal — give a \"distance\" instead.")
                }
                distance = requested >= 0 ? resolved : -resolved
            }
            let profile = execProfileRef(sketchID: sketchID, seed: seed, in: session)
            let plane = PlaneRef(source: .sketch(sketchID))
            // A non-zero taper is a genuinely different construction (a loft),
            // so it records as .draftExtrude; zero stays the straight prism.
            if abs(taperDegrees) > 1e-9 {
                return await record(FeatureNode(
                    name: "Draft Extrude",
                    kind: .draftExtrude(profile: profile, plane: plane,
                                        distance: Expr(value: distance),
                                        taperAngle: Expr(value: taperDegrees),
                                        symmetric: symmetric, boolean: intent),
                    outputBodyIDs: [BodyID()]), on: viewModel)
            }
            return await record(FeatureNode(
                name: "Extrude",
                kind: .extrude(
                    profile: profile, plane: plane,
                    distance: Expr(value: distance),
                    symmetric: symmetric,
                    boolean: intent,
                    extraProfiles: []),
                outputBodyIDs: [BodyID()]), on: viewModel)

        case let .revolve(sketchID, seed, axis, angleDegrees, booleanOp, targets, elevation):
            guard session.document.sketches.contains(where: { $0.id == sketchID }) else {
                return execMissing("sketch", sketchID.raw.uuidString)
            }
            if let bad = missingBody(targets, session) { return bad }
            let intent = BooleanIntent(op: booleanOp, resolvedTargets: targets.map { bodyRef($0, session) })
            return await record(FeatureNode(
                name: "Revolve",
                kind: .revolve(
                    profile: execProfileRef(sketchID: sketchID, seed: seed,
                                            in: session),
                    plane: PlaneRef(source: .sketch(sketchID)),
                    axis: AxisRef(source: .explicit(axis)),
                    angle: Expr(value: angleDegrees),
                    boolean: intent,
                    elevation: elevation == 0 ? nil : Expr(value: elevation)),
                outputBodyIDs: [BodyID()]), on: viewModel)

        case let .pattern(bodyID, spec, extraIDs, booleanOp, targets):
            if let bad = missingBody([bodyID] + extraIDs + targets, session) { return bad }
            let result = PatternBuild.normalised(
                BooleanIntent(op: booleanOp, resolvedTargets: targets.map { bodyRef($0, session) }))
            // Its bodies become the step's own, and a replay can't bring back
            // one no step made: it would be lost.
            if result != nil,
               let loose = ([bodyID] + extraIDs + targets).first(where: { session.producer(of: $0) == nil }) {
                return .failure(409, "Conflict", error: "body_without_history",
                                message: "Body \(loose.raw.uuidString) was not made by a feature (an import or a copy), "
                                    + "so a pattern's boolean can't be recorded on it. Nothing was changed.")
            }
            // instanceCount includes the original, so each source emits
            // instanceCount-1 NEW bodies.
            let outputs = PatternBuild.outputIDs(
                sources: [bodyID] + extraIDs, result: result,
                copies: (0..<((1 + extraIDs.count) * max(0, spec.instanceCount - 1))).map { _ in BodyID() })
            let extras = extraIDs.map { bodyRef($0, session) }
            let name: String
            switch spec.kind {
            case .linear: name = "Linear Pattern"
            case .circular: name = "Circular Pattern"
            case .alongPath: name = "Path Pattern"
            }
            return await record(FeatureNode(
                name: name,
                kind: .pattern(body: bodyRef(bodyID, session), spec: spec,
                               extraBodies: extras.isEmpty ? nil : extras, result: result),
                outputBodyIDs: outputs), on: viewModel)

        case let .mirror(bodyID, plane, keepOriginal):
            if let bad = missingBody([bodyID], session) { return bad }
            return await record(FeatureNode(
                name: "Mirror",
                kind: .mirror(body: bodyRef(bodyID, session),
                              plane: PlaneRef(source: .explicit(plane)),
                              keepOriginal: keepOriginal),
                outputBodyIDs: [BodyID()]), on: viewModel)

        case let .transform(bodyID, delta):
            if let bad = missingBody([bodyID], session) { return bad }
            // In place, like a boolean: the body keeps its id; the fresh output
            // id is the graph's convention for "replaces, adds nothing".
            return await record(FeatureNode(
                name: "Move",
                kind: .transform(body: bodyRef(bodyID, session), delta: delta),
                outputBodyIDs: [BodyID()]), on: viewModel)

        case let .boolean(kindName, target, tools):
            if let bad = missingBody([target] + tools, session) { return bad }
            guard let kind = BooleanKind(rawValue: kindName) else {
                return .failure(400, "Bad Request", error: "unknown_boolean_kind",
                                message: "'\(kindName)' is not a boolean kind.")
            }
            return await record(FeatureNode(
                name: kindName.capitalized,
                kind: .boolean(kind: kind,
                               target: bodyRef(target, session),
                               tools: tools.map { bodyRef($0, session) }),
                outputBodyIDs: [BodyID()]), on: viewModel)

        case let .sweep(sketchID, seed, spine, booleanOp, targets, helix):
            guard session.document.sketches.contains(where: { $0.id == sketchID }) else {
                return execMissing("sketch", sketchID.raw.uuidString)
            }
            if let bad = missingBody(targets, session) { return bad }
            let intent = BooleanIntent(op: booleanOp, resolvedTargets: targets.map { bodyRef($0, session) })
            return await record(FeatureNode(
                name: helix == nil ? "Sweep" : "Helix Sweep",
                kind: .sweep(
                    profile: execProfileRef(sketchID: sketchID, seed: seed,
                                            in: session),
                    plane: PlaneRef(source: .sketch(sketchID)),
                    spine: spine.map(PointWrapper.init),
                    boolean: intent,
                    helix: helix),
                outputBodyIDs: [BodyID()]), on: viewModel)

        case let .loft(sections, booleanOp, targets, periodic, start, end):
            // Always a designed loft: exact, holes included, or a mesh with a warning.
            var refs: [LoftSectionRef] = []
            for section in sections {
                switch section {
                case let .profile(sketch, seed):
                    guard session.document.sketches.contains(where: { $0.id == sketch }) else {
                        return execMissing("sketch", sketch.raw.uuidString)
                    }
                    refs.append(.profile(execProfileRef(sketchID: sketch, seed: seed, in: session)))
                case let .face(bodyID, face):
                    let context: (body: Body, brep: BRepHandle)
                    switch identityContext(bodyID, session) {
                    case let .ok(body, brep): context = (body, brep)
                    case let .reply(reply): return reply
                    }
                    switch mintFaceRefs([face], context: context, bodyRef: bodyRef(bodyID, session), session) {
                    case let .ok(minted): refs.append(.face(minted[0]))
                    case let .reply(reply): return reply
                    }
                }
            }
            if let bad = missingBody(targets, session) { return bad }
            let intent = BooleanIntent(op: booleanOp, resolvedTargets: targets.map { bodyRef($0, session) })
            let design = LoftDesign(sections: refs, periodic: periodic, start: start, end: end)
            return await record(FeatureNode(
                name: "Loft",
                kind: .designedLoft(design, boolean: intent),
                outputBodyIDs: [BodyID()]), on: viewModel)

        case let .blend(bodyID, isFillet, amount, edges):
            return await execBlend(body: bodyID, isFillet: isFillet, amount: amount,
                             edgeIndices: edges, on: viewModel)

        case let .shell(bodyID, thickness, openFaces, corner):
            return await execShell(body: bodyID, thickness: thickness,
                             openFaces: openFaces, corner: corner, on: viewModel)

        case let .pushPull(bodyID, face, distance, radial):
            return await execSingleFace(body: bodyID, face: face, name: "Push/Pull",
                                  on: viewModel) { ref in
                .pushPull(face: ref, distance: Expr(value: distance),
                          mode: radial ? .cylinderRadial : .planarAxial)
            }

        case let .moveFace(bodyID, face, delta):
            return await execSingleFace(body: bodyID, face: face, name: "Move Face",
                                  on: viewModel) { .moveFace(face: $0, delta: PointWrapper(delta)) }

        case let .scaleFace(bodyID, face, factor):
            return await execSingleFace(body: bodyID, face: face, name: "Scale Face",
                                  on: viewModel) { .scaleFace(face: $0, factor: Expr(value: factor)) }

        case let .rotateFace(bodyID, face, angleDegrees, axis):
            return await execSingleFace(body: bodyID, face: face, name: "Rotate Face",
                                  on: viewModel) { ref in
                // FeatureKind.rotateFace's Expr is RADIANS; the wire is degrees.
                .rotateFace(face: ref, angle: Expr(value: angleDegrees * .pi / 180),
                            axis: PointWrapper(axis))
            }

        case let .rotateAroundAxis(bodyIDs, faces, edges, axisPoint, axisDirection, angleDegrees, copy):
            return await execRotateAroundAxis(
                bodyIDs: bodyIDs,
                faces: faces,
                edges: edges,
                axisPoint: axisPoint,
                axisDirection: axisDirection,
                angleDegrees: angleDegrees,
                copy: copy,
                on: viewModel
            )

        case let .deleteFace(bodyID, faces):
            return await execDeleteFace(body: bodyID, faces: faces, on: viewModel)

        case let .draftFace(bodyID, face, neutralOrigin, neutralNormal, angleDegrees):
            return await execDraftFace(body: bodyID, face: face, neutralOrigin: neutralOrigin,
                                 neutralNormal: neutralNormal, degrees: angleDegrees,
                                 on: viewModel)
        case let .replaceFace(bodyID, face, origin, normal, flip):
            return await execReplaceFace(body: bodyID, face: face,
                                   targetOrigin: origin, targetNormal: normal,
                                   flip: flip, on: viewModel)

        case let .imprint(bodyID, sketchIDs):
            if let bad = missingBody([bodyID], session) { return bad }
            if let missing = sketchIDs.first(where: { id in !session.document.sketches.contains { $0.id == id } }) {
                return execMissing("sketch", missing.raw.uuidString)
            }
            return await record(FeatureNode(
                name: "Imprint Edge",
                kind: .imprint(body: bodyRef(bodyID, session), sketches: sketchIDs),
                outputBodyIDs: [bodyID]), on: viewModel)

        case let .setMaterial(bodies, material):
            if let bad = missingBody(bodies, session) { return bad }
            session.perform(SetMaterialCommand(bodyIDs: Set(bodies), material: material.clamped,
                                               document: session.document))
            return await execOK(viewModel, ["bodyIDs": bodies.map { $0.raw.uuidString }, "undoSteps": 1])

        case let .setHidden(ids, allSketches, hidden):
            let document = session.document
            var items: [DocumentItemRef] = allSketches ? document.sketches.map { .sketch($0.id) } : []
            for raw in ids {
                if document.bodies.contains(where: { $0.id.raw == raw }) {
                    items.append(.body(BodyID(raw: raw)))
                } else if document.sketches.contains(where: { $0.id.raw == raw }) {
                    items.append(.sketch(SketchID(raw: raw)))
                } else if document.planes.contains(where: { $0.id.raw == raw }) {
                    items.append(.plane(ConstructionPlaneID(raw: raw)))
                } else {
                    return execMissing("item", raw.uuidString)
                }
            }
            for item in items { viewModel.setItemHidden(item, hidden: hidden) }
            return await execOK(viewModel, ["count": items.count, "undoSteps": items.count])

        case let .rename(id, name):
            let document = session.document
            let target: (item: DocumentItemRef, was: String)
            if let body = document.bodies.first(where: { $0.id.raw == id }) {
                target = (.body(body.id), body.name)
            } else if let sketch = document.sketches.first(where: { $0.id.raw == id }) {
                target = (.sketch(sketch.id), sketch.name)
            } else {
                return execMissing("item", id.uuidString)
            }
            // Renaming to the name it has is not an edit: no undo step.
            if target.was != name {
                session.perform(RenameItemCommand(item: target.item, before: target.was, after: name))
            }
            return await execOK(viewModel, ["id": id.uuidString, "name": name, "previousName": target.was,
                                      "undoSteps": target.was == name ? 0 : 1])

        case let .select(ids):
            let document = session.document
            for raw in ids where !document.bodies.contains(where: { $0.id.raw == raw }) {
                return execMissing("body", raw.uuidString)
            }
            viewModel.selection = Set(ids.map { BodyID(raw: $0) })
            return await execOK(viewModel, ["selection": ids.map(\.uuidString), "undoSteps": 0])

        case let .section(origin, normal, sectionOnly, twoD):
            guard let normal else {
                viewModel.endSection()
                return await execOK(viewModel, ["section": false, "undoSteps": 0])
            }
            viewModel.endSection()
            viewModel.applySectionPlane(SketchPlane.readable(origin: origin, normal: normal))
            if sectionOnly { viewModel.toggleSectionOnly() }
            if twoD { viewModel.toggle2DSectionView() }
            let interfering = viewModel.sectionInterferingBodyIDs.map(\.raw.uuidString).sorted()
            return await execOK(viewModel, ["section": true, "interferingBodyIDs": interfering, "undoSteps": 0])

        case let .accuracyReport(reference, model, tolerance, show):
            // The sheet itself, on screen, exactly as the person would open
            // it — so a recording of an assistant at work shows the app's
            // own report, not a number in a reply.
            guard show else {
                viewModel.accuracyReportRequest = nil
                viewModel.showAccuracyReportSheet = false
                return await execOK(viewModel, ["accuracyReport": false, "undoSteps": 0])
            }
            if let missing = missingBody([reference, model], session) { return missing }
            viewModel.accuracyReportRequest = AccuracyReportRequest(reference: reference, model: model, toleranceMM: tolerance)
            viewModel.showAccuracyReportSheet = true
            return await execOK(viewModel, ["accuracyReport": true, "undoSteps": 0])

        case let .deviationPreview(reference, model, tolerance, maxMM, panel, show):
            // The colours on the part, for the person and for the next
            // screenshot: measured here and now (a few seconds on a dense
            // scan, spread over the cores), so the reply carries the numbers.
            guard show else {
                viewModel.endDeviationPreview()
                return await execOK(viewModel, ["deviationPreview": false, "undoSteps": 0])
            }
            if let missing = missingBody([reference, model], session) { return missing }
            guard reference != model else {
                return .failure(400, "Bad Request", error: "same_body",
                                message: "reference and model are the same body; compare two different ones.")
            }
            let document = session.document
            guard let ref = document.body(with: reference), let mdl = document.body(with: model) else {
                return execMissing("body", reference.raw.uuidString)
            }
            let limit = maxMM ?? max(tolerance * 5, 1)
            guard let preview = DeviationPreview.make(reference: ref, model: mdl, toleranceMM: tolerance, maxMM: limit) else {
                return .failure(409, "Conflict", error: "nothing_to_compare", message: "One of the bodies has no geometry.")
            }
            viewModel.deviationPreviewComputing = false
            viewModel.deviationPreview = preview
            viewModel.deviationPanelHidden = !panel
            var reply: [String: Any] = preview.stats.wire
            reply["deviationPreview"] = true
            reply["toleranceMM"] = tolerance
            reply["maxMM"] = limit
            reply["panel"] = panel
            reply["undoSteps"] = 0
            return await execOK(viewModel, reply)

        case let .visualize(on, args):
            guard on else {
                viewModel.exitVisualize()
                return await execOK(viewModel, ["visualize": false, "undoSteps": 0])
            }
            viewModel.enterVisualize()
            viewModel.visualizePanelHidden = !args.panel
            let environment = args.applied(to: viewModel.visualizationEnvironment)
            let before = viewModel.session.document.visualization
            viewModel.setEnvironment(environment)
            let saved = viewModel.session.document.visualization
            return await execOK(viewModel, ["visualize": true, "preset": saved.preset,
                                      "lightRotation": saved.lightRotation, "sunElevation": saved.sunElevation,
                                      "lightIntensity": saved.lightIntensity, "background": saved.background.rawValue,
                                      "groundShadow": saved.groundShadow, "panel": args.panel,
                                      "undoSteps": saved == before ? 0 : 1])
        }
    }

    /// Append a node and evaluate it. Reports the eval errors rather than a bare
    /// success: a feature that lands in History but produces no body is exactly
    /// the "silent no-op" failure this bridge exists to make visible.
    private func record(_ node: FeatureNode, extra: [DocumentCommand] = [],
                        on viewModel: EditorViewModel) async -> AgentResponse {
        let session = viewModel.session
        // Revisions, not just ids. A boolean REPLACES its target in place, so it
        // adds no new body — reporting "produced nothing" on a subtract that had
        // just removed 4.5 million mm3 was the first thing this endpoint got
        // wrong in real use. What matters is whether the document moved at all.
        var before: [BodyID: UInt64] = [:]
        for body in session.document.bodies { before[body.id] = body.meshRevision }
        // Append and rebuild as ONE undo step, the way the interactive tools
        // commit. This used to be `record` + `rebuildFrom`: two steps when the
        // feature built, but ONE when it failed (a rebuild that changes no
        // body commits nothing), while the reply always said `undoSteps: 2`,
        // so a caller undoing twice after a failure also reverted the feature
        // before it (a reported bug, 2026-09-16). And one
        // undo of a feature that built reverted only its rebuild, leaving the
        // node in History over the old bodies.
        await session.recordAndRebuild([node], extra: extra, title: node.name).landed()

        var produced: [BodyID] = []
        var changed: [BodyID] = []
        var surviving = Set<BodyID>()
        for body in session.document.bodies {
            surviving.insert(body.id)
            guard let was = before[body.id] else { produced.append(body.id); continue }
            if was != body.meshRevision { changed.append(body.id) }
        }
        let removed = before.keys.filter { !surviving.contains($0) }

        var payload: [String: Any] = [
            "featureID": node.id.raw.uuidString,
            "feature": node.name,
            "producedBodyIDs": produced.map(\.raw.uuidString),
            "changedBodyIDs": changed.map(\.raw.uuidString),
            "removedBodyIDs": removed.map(\.raw.uuidString),
            "undoSteps": 1,
        ]
        // Keyed by feature id, so an agent can tell ITS node failing from an
        // unrelated upstream node that was already broken.
        let errors = session.lastEvalErrors
        if !errors.isEmpty {
            payload["evalErrors"] = Dictionary(uniqueKeysWithValues:
                errors.map { ($0.key.raw.uuidString, String(describing: $0.value)) })
        }

        // THIS node failing is the signal that matters, and it has to be
        // unmissable. `changed` alone cannot carry it: `rebuildFrom` re-emits
        // bodies and bumps `meshRevision` on nodes it did not semantically
        // touch, so a failed feature can still look like it moved something.
        if let mine = errors[node.id] {
            payload["failed"] = true
            var message = "\(node.name) was recorded but did not build: \(mine)."
            // A kernel failure names its own cause; the others usually mean the profile.
            if case .kernelFailure = mine {} else {
                message += " For a profile feature the usual cause is a seed point outside any closed region."
            }
            payload["message"] = message
        } else if let warning = session.lastEvalWarnings[node.id] {
            // Built, but not as asked (a loft that is a mesh): never silent.
            payload["warning"] = warning
        } else if produced.isEmpty && changed.isEmpty && removed.isEmpty {
            payload["warning"] = "The feature was recorded but changed nothing — no body was "
                + "added, modified or removed. For a boolean, check the tools actually "
                + "intersect the target."
        }
        return await execOK(viewModel, payload)
    }

    /// The ProfileRef an exec'd profile feature records — minted the way the
    /// interactive commit mints one: the innermost region at the seed, with
    /// its HOLES detected and recorded explicitly. `resolveProfile` only
    /// punches holes named in `holeEntityIDs` (a persisted empty list must
    /// keep meaning "no holes" for old documents), so leaving them off here
    /// silently extruded a ring as its full outer disc — found live by the
    /// a filleted cover's boss band overshooting its volume by exactly the
    /// hole's area.
    private func execProfileRef(sketchID: SketchID, seed: SIMD2<Double>,
                                in session: DocumentSession) -> ProfileRef {
        guard let sketch = session.document.sketches.first(where: { $0.id == sketchID }),
              let outer = ProfileDetector.profiles(at: seed, in: sketch).first else {
            // No region at the seed: record the seed-only ref, and replay
            // reports the honest "seed point outside any closed region".
            return ProfileRef(sketchID: sketchID, entityIDs: [],
                              holeEntityIDs: [], seedPoint: seed)
        }
        let holes = ProfileDetector.holes(
            of: outer, among: ProfileDetector.detectProfiles(in: sketch))
        return ProfileRef(
            sketchID: sketchID,
            entityIDs: Array(outer.sourceEntityIDs),
            holeEntityIDs: holes.map { Array($0.sourceEntityIDs) },
            seedPoint: seed)
    }

    private func bodyRef(_ id: BodyID, _ session: DocumentSession) -> BodyRef {
        BodyRef(producer: session.producer(of: id)?.id ?? FeatureID(), bodyID: id)
    }

    private func missingBody(_ ids: [BodyID], _ session: DocumentSession) -> AgentResponse? {
        let known = Set(session.document.bodies.map(\.id))
        guard let missing = ids.first(where: { !known.contains($0) }) else { return nil }
        return execMissing("body", missing.raw.uuidString)
    }

    private func execMissing(_ what: String, _ id: String) -> AgentResponse {
        .failure(404, "Not Found", error: "unknown_\(what)",
                 message: "No \(what) with id \(id) in this document. GET /v1/state for what exists.")
    }

    /// Every exec reply carries the post-op state, so an agent never needs a
    /// second round trip to see what its own call did.
    /// Set while a PERSON has the channel on (Settings ▸ AI Assistant): they
    /// are watching an assistant build, so whenever an operation adds or
    /// changes a body the view re-frames the model. A new design's camera
    /// spans about 14 mm — without this, the first real Claude Desktop run
    /// showed its owner the INSIDE of a 110 mm pot until the assistant
    /// happened to fit the view a minute later. A developer's `M3D_AGENT`
    /// session keeps the camera where its script put it.
    var framesAssistantWork = false

    private func execOK(_ viewModel: EditorViewModel, _ extra: [String: Any]) async -> AgentResponse {
        // Any rebuild the op queued lands before the reply is built.
        await viewModel.session.rebuildsSettled()
        await viewModel.session.evalErrorsSettled()
        if framesAssistantWork {
            let touched = ["producedBodyIDs", "changedBodyIDs"].contains { !((extra[$0] as? [Any]) ?? []).isEmpty }
            if touched { _ = viewModel.runCommand("view.fit") }
        }
        var payload = snapshot(of: viewModel)
        for (k, v) in extra { payload[k] = v }
        return .ok(payload)
    }

    // MARK: - Kernel sub-shape discovery + identity-addressed exec ops
    // (/v1/edges, /v1/faces, feature.fillet/chamfer/shell — step 4b/5 wiring)

    /// The analytic body with FRESH identity maps, or the reply explaining
    /// why not. Blends/shell over the wire address kernel indices, and an
    /// index against a stale build would blend the wrong thing — the same
    /// revision guard the interactive mint sites use.
    private enum IdentityContext {
        case ok(body: Body, brep: BRepHandle)
        case reply(AgentResponse)
    }

    private func identityContext(_ bodyID: BodyID,
                                 _ session: DocumentSession) -> IdentityContext {
        guard let body = session.document.bodies.first(where: { $0.id == bodyID }) else {
            return .reply(execMissing("body", bodyID.raw.uuidString))
        }
        guard let brep = body.brep else {
            return .reply(.failure(409, "Conflict", error: "mesh_only_body",
                message: "'\(body.name)' carries no analytic kernel shape, so it has "
                       + "no addressable edges or faces. Only brep bodies blend/shell over exec."))
        }
        // NO revision guard here: sub-shape GEOMETRY (adjacency, face info)
        // is read from the CURRENT brep and cannot be stale. Only the
        // retained NAME maps can be, and `freshNames` handles that — a
        // stale map yields refs without names, never wrong geometry. (The
        // old blanket stale_identity 409 made every undo a dead end.)
        return .ok(body: body, brep: brep)
    }

    /// The body's kernel-face names ONLY when they describe its current
    /// revision — the same staleness rule the interactive mint sites use. A
    /// stale map yields [:], and refs simply go name-less.
    private func freshNames(for body: Body,
                            _ session: DocumentSession) -> [Int: ElementName] {
        guard session.lastNamingRevisions[body.id] == body.meshRevision else {
            return [:]
        }
        return session.lastKernelNames[body.id] ?? [:]
    }

    /// JSON-safe rendering of an Encodable identity value.
    private func jsonObject<T: Encodable>(_ value: T) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    /// `GET /v1/section?body=&normal=&origin=&xAxis=&deflection=`: the plane
    /// cut through the body's PLACED solid (its transform applied, so pattern
    /// instances and moved bodies cut where they sit), chained into loops in
    /// the plane frame. Mesh-only bodies are refused like /v1/edges.
    private func section(bodyID: String, origin: SIMD3<Double>, normal: SIMD3<Double>,
                         xAxisHint: SIMD3<Double>?, deflection: Double,
                         on viewModel: EditorViewModel) -> AgentResponse {
        guard let uuid = UUID(uuidString: bodyID) else {
            return execMissing("body", bodyID)
        }
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(BodyID(raw: uuid), viewModel.session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        let placed = OCCTKernel.transformed(context.brep, by: context.body.transform) ?? context.brep
        let n = simd_normalize(normal)
        let pieces = OCCTKernel.sectionPolylines(placed, origin: origin, normal: n, deflection: deflection)
        let frame = SectionKit.frame(normal: n, xAxisHint: xAxisHint)
        let loops = SectionKit.loops(from: pieces, origin: origin, xAxis: frame.xAxis, yAxis: frame.yAxis)
        return .ok([
            "body": context.body.id.raw.uuidString,
            "plane": [
                "origin": [origin.x, origin.y, origin.z],
                "normal": [n.x, n.y, n.z],
                "xAxis": [frame.xAxis.x, frame.xAxis.y, frame.xAxis.z],
                "yAxis": [frame.yAxis.x, frame.yAxis.y, frame.yAxis.z],
            ],
            "count": loops.count,
            "loops": loops.map { loop -> [String: Any] in
                ["closed": loop.closed, "area": loop.area,
                 "points": loop.points.map { [$0.x, $0.y] }]
            },
        ])
    }

    /// `GET /v1/accuracy`: both bodies placed in the world (mesh-only or
    /// analytic alike — a scan has no B-rep), compared by `AccuracyKit`.
    enum AccuracyOutcome {
        case report(AccuracyReport)
        case refused(AgentResponse)
    }

    func accuracyReport(_ query: AccuracyQuery, on viewModel: EditorViewModel) -> AccuracyOutcome {
        let document = viewModel.session.document
        func body(_ id: String) -> (Body?, AgentResponse?) {
            guard let uuid = UUID(uuidString: id) else { return (nil, execMissing("body", id)) }
            guard let found = document.bodies.first(where: { $0.id.raw == uuid }) else {
                return (nil, execMissing("body", id))
            }
            guard found.render.indices.count >= 3 else {
                return (nil, .failure(409, "Conflict", error: "empty_body",
                                      message: "'\(found.name)' has no triangles to compare."))
            }
            return (found, nil)
        }
        let (referenceBody, referenceProblem) = body(query.referenceID)
        guard let reference = referenceBody else { return .refused(referenceProblem!) }
        let (modelBody, modelProblem) = body(query.modelID)
        guard let model = modelBody else { return .refused(modelProblem!) }
        guard reference.id != model.id else {
            return .refused(.failure(400, "Bad Request", error: "same_body",
                                     message: "reference and model are the same body; compare two different ones."))
        }
        guard let report = AccuracyKit.compare(reference: AccuracyMesh(body: reference),
                                               model: AccuracyMesh(body: model), options: query.options) else {
            return .refused(.failure(409, "Conflict", error: "nothing_to_compare",
                                     message: "One of the bodies has no geometry."))
        }
        return .report(report)
    }

    private func listEdges(bodyID: String, on viewModel: EditorViewModel) -> AgentResponse {
        guard let uuid = UUID(uuidString: bodyID) else {
            return execMissing("body", bodyID)
        }
        let session = viewModel.session
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(BodyID(raw: uuid), session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        let adjacency = OCCTKernel.edgeFaceAdjacency(context.brep)
        let names = freshNames(for: context.body, session)
        let edgeNames = ElementNaming.edgeNames(adjacency: adjacency, names: names)

        // Geometry per kernel edge: which edges get any is decided mesh-side
        // (a crease), the midpoint is the kernel curve's, and nothing
        // depends on the order the mesh edges arrive in
        // (`OCCTKernel.edgeGeometry`).
        let geometry = OCCTKernel.edgeGeometry(
            context.brep,
            meshEdges: EdgeTopology.selectableEdges(from: context.body.render),
            tolerance: OCCTKernel.matchTolerance(for: context.brep))

        let rows = adjacency.sorted { $0.edge < $1.edge }.map { triple -> [String: Any] in
            var row: [String: Any] = [
                "index": triple.edge,
                "faces": [triple.faceA, triple.faceB],
            ]
            if let edge = geometry[triple.edge] {
                // WORLD space, like /v1/state's bounds: the render mesh and
                // the brep are both in the body's local frame, and a body
                // that has been moved (Transform › Move/Rotate, or a
                // feature.transform) carries that move in `transform`. A
                // caller picking "the vertical edges between y=40 and 270"
                // must see the same numbers the bounds report.
                let world = context.body.transform.applying(to: edge.midpoint)
                row["midpoint"] = [world.x, world.y, world.z]
                row["lengthMM"] = edge.length
                row["convex"] = edge.isConvex
            }
            if let name = edgeNames[triple.edge], let encoded = jsonObject(name) {
                row["name"] = encoded
            }
            return row
        }
        return .ok([
            "body": context.body.id.raw.uuidString,
            "count": rows.count,
            "edges": rows,
            "message": "Indices feed feature.fillet/chamfer's args.edges. "
                     + "Edges without a name still blend; ones missing "
                     + "entirely are seams/borders, which never blend.",
        ])
    }


    /// GET /v1/export — the Export menu's bytes. Read-only, so it needs no
    /// `DocumentCommand`; it calls the same exporters `EditorViewModel` does,
    /// but reports failures as typed replies instead of a user-facing alert
    /// an agent cannot see. `bodyIDs` empty = the whole design (hidden bodies
    /// included, as in the menu). The app's world is already Z-up, so `zUp`
    /// keeps the design oriented as modelled (matching a slicer's bed frame).
    private func export(_ format: AgentExportFormat, bodyIDs: [String], zUp: Bool, materialLibrary: String?,
                        from viewModel: EditorViewModel) -> AgentResponse {
        var bodies = viewModel.session.document.bodies
        if !bodyIDs.isEmpty {
            var picked: [Body] = []
            for raw in bodyIDs {
                guard let id = UUID(uuidString: raw) else {
                    return .failure(400, "Bad Request", error: "bad_uuid",
                                    message: "'\(raw)' is not a body id — ids come from /v1/state.")
                }
                guard let body = bodies.first(where: { $0.id.raw == id }) else {
                    return .failure(404, "Not Found", error: "unknown_body",
                                    message: "No body \(raw) in this design — ids come from /v1/state.")
                }
                picked.append(body)
            }
            bodies = picked
        }
        guard !bodies.isEmpty else {
            return .failure(409, "Conflict", error: "nothing_to_export",
                            message: "The design has no solid bodies to export.")
        }
        let data: Data
        switch format {
        case .stl: data = STLExporter.binarySTL(bodies: bodies)
        case .obj: data = Data(OBJExporter.obj(bodies: bodies, materialLibrary: materialLibrary).utf8)
        case .mtl:
            guard let library = OBJExporter.mtl(bodies: bodies) else {
                return .failure(409, "Conflict", error: "no_materials",
                                message: "Nothing here has a material, so there is no .mtl to write. "
                                       + "The .obj is complete on its own.")
            }
            data = Data(library.utf8)
        case .threeMF: data = ThreeMFExporter.threeMF(bodies: bodies, yUp: false)
        case .glb: data = GLBExporter.glb(bodies: bodies)
        case .step:
            switch STEPKit.export(bodies: bodies) {
            case let .success(step, _): data = step
            case .nothingAnalytic:
                return .failure(409, "Conflict", error: "mesh_only_body",
                                message: "None of these bodies has an analytic B-rep, so there is nothing "
                                       + "to write to STEP. Export stl, obj or 3mf instead.")
            case .failed:
                return .failure(500, "Internal Server Error", error: "export_failed",
                                message: "The STEP writer failed on this design.")
            }
        }
        var response = AgentResponse(status: 200, reason: "OK", contentType: format.contentType, body: data)
        // The file's overall size, in the orientation it was written: what an
        // assistant needs to confirm "the 15 cm pot" really is 150 mm tall
        // (the first real follow-up request could not, and said so).
        if let box = MeasureKit.boundingBox(bodies: bodies) {
            let size = box.max - box.min
            response.info["Size-MM"] = [size.x, size.y, size.z].map { String(format: "%.2f", $0) }.joined(separator: " x ")
        }
        response.info["Bodies"] = String(bodies.count)
        return response
    }

    /// GET /v1/sketches — every sketch with its plane and entities, in
    /// sketch (u, v) millimetres. Added while building parts
    /// by touch (2026-09-04): a polyline that would not close
    /// could only be diagnosed from pixels until the entities themselves were
    /// readable.
    private func listSketches(on viewModel: EditorViewModel) -> AgentResponse {
        func v2(_ p: SIMD2<Double>) -> [Double] { [p.x, p.y] }
        func v3(_ p: SIMD3<Double>) -> [Double] { [p.x, p.y, p.z] }
        let sketches: [[String: Any]] = viewModel.session.document.sketches.map { sketch in
            let entities: [[String: Any]] = sketch.entities.map { entity in
                var row: [String: Any] = ["id": entity.id.uuidString,
                                          "construction": sketch.constructionEntityIDs.contains(entity.id)]
                switch entity {
                case let .line(_, a, b):
                    row["kind"] = "line"; row["a"] = v2(a); row["b"] = v2(b)
                    row["lengthMM"] = simd_length(b - a)
                case let .rect(_, lo, hi):
                    row["kind"] = "rect"; row["min"] = v2(lo); row["max"] = v2(hi)
                case let .circle(_, c, r):
                    row["kind"] = "circle"; row["center"] = v2(c); row["radius"] = r
                case let .arc(_, c, r, a0, a1):
                    row["kind"] = "arc"; row["center"] = v2(c); row["radius"] = r
                    row["startAngle"] = a0; row["endAngle"] = a1
                case let .ellipse(_, c, rx, ry, rot):
                    row["kind"] = "ellipse"; row["center"] = v2(c)
                    row["radiusX"] = rx; row["radiusY"] = ry; row["rotation"] = rot
                case let .polygon(_, c, r, sides, rot):
                    row["kind"] = "polygon"; row["center"] = v2(c); row["radius"] = r
                    row["sides"] = sides; row["rotation"] = rot
                case let .spline(_, points, closed):
                    row["kind"] = "spline"; row["points"] = points.map(v2); row["closed"] = closed
                }
                return row
            }
            let constraints: [[String: Any]] = sketch.constraints.map { c in
                ["kind": "\(c.kind)", "refs": c.refs.map { "\($0)" }]
            }
            return ["id": sketch.id.raw.uuidString, "name": sketch.name,
                    "hidden": sketch.isHidden,
                    "plane": ["origin": v3(sketch.plane.origin), "xAxis": v3(sketch.plane.xAxis),
                              "yAxis": v3(sketch.plane.yAxis)],
                    "entityCount": entities.count, "entities": entities,
                    "constraints": constraints,
                    "dimensionCount": sketch.dimensions.count]
        }
        return .ok(["sketches": sketches, "count": sketches.count])
    }

    /// `/v1/measure`: the Measure panel's readings, computed the same way.
    private func measure(_ requested: [AgentMeasureItem], deltas: Bool,
                         on viewModel: EditorViewModel) -> AgentResponse {
        let document = viewModel.session.document
        func bad(_ message: String) -> AgentResponse {
            .failure(400, "Bad Request", error: "bad_measure_items", message: message)
        }
        var items: [MeasureItem] = []
        for (i, entry) in requested.enumerated() {
            switch entry {
            case .point(let p):
                items.append(.point(p))
            case .body(let id):
                guard let body = document.body(with: BodyID(raw: id)) else { return bad("items[\(i)]: no body \(id)") }
                items.append(.body(body))
            case .face(let id, let index), .edge(let id, let index):
                guard let body = document.body(with: BodyID(raw: id)) else { return bad("items[\(i)]: no body \(id)") }
                guard body.brep != nil else {
                    return bad("items[\(i)]: “\(body.name)” is a mesh with no kernel faces or edges; measure the whole body.")
                }
                let world = MeasureItem.worldBRep(of: body)
                if case .face = entry {
                    let item = MeasureItem.face(of: body, kernelIndex: index, triangles: [], world: world)
                    guard item.kernel != nil else { return bad("items[\(i)]: “\(body.name)” has no face \(index) — /v1/faces lists them.") }
                    items.append(item)
                } else {
                    let item = MeasureItem.edge(of: body, kernelIndex: index, polyline: [], world: world)
                    guard item.kernel != nil else { return bad("items[\(i)]: “\(body.name)” has no edge \(index) — /v1/edges lists them.") }
                    items.append(item)
                }
            case let .sketchEntity(sketchID, entityID):
                guard let sketch = document.sketches.first(where: { $0.id.raw == sketchID }),
                      let entity = sketch.entities.first(where: { $0.id == entityID })
                else { return bad("items[\(i)]: no entity \(entityID) in sketch \(sketchID) — /v1/sketches lists them.") }
                items.append(MeasureItem.sketchEntity(entity, sketchID: sketch.id, plane: sketch.plane))
            }
        }
        let rows = MeasureQuery.rows(for: items, deltas: deltas).map { row -> [String: Any] in
            [
                "kind": row.kind.rawValue,
                "title": row.title,
                "value": row.value,
                "unit": ["length": "mm", "angle": "deg", "area": "mm2", "volume": "mm3"][row.quantity.rawValue] ?? "",
                "text": EditorViewModel.formattedReading(row.value, quantity: row.quantity),
                "points": row.points.map { [$0.x, $0.y, $0.z] },
            ]
        }
        return .ok(["items": requested.count, "rows": rows])
    }

    private func listFaces(bodyID: String, on viewModel: EditorViewModel) -> AgentResponse {
        guard let uuid = UUID(uuidString: bodyID) else {
            return execMissing("body", bodyID)
        }
        let session = viewModel.session
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(BodyID(raw: uuid), session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        // KERNEL-SIDE, not the mesh table: the table's triangle sets index
        // the body's RENDER, and for assigned-render bodies (revolve/sweep/
        // loft) that is a DIFFERENT tessellation than the channel's — the
        // vote then produced duplicate/wrong indices for a revolved washer
        // (measured 2026-09-01, two faces both claiming index 1). Face
        // geometry from the brep itself cannot misalign and cannot go stale.
        let names = freshNames(for: context.body, session)
        // Centroids and normals in WORLD space (see listEdges): the brep is
        // local, the body's `transform` carries any move/rotate it has had.
        let placement = context.body.transform
        let rows = OCCTKernel.faceInfo(context.brep).map { info -> [String: Any] in
            let centroid = placement.applying(to: info.centroid)
            let normal = simd_normalize(placement.rotation.act(info.normal))
            var row: [String: Any] = [
                "index": info.index,
                "areaMM2": info.area,
                "centroid": [centroid.x, centroid.y, centroid.z],
                "normal": [normal.x, normal.y, normal.z],
            ]
            switch info.signature?.kind {
            case .planar:
                row["kind"] = "planar"
            case let .cylindrical(radius):
                row["kind"] = "cylindrical"
                row["radiusMM"] = radius
            case nil:
                // Torus/sphere/swept surfaces: listed for discovery, but a
                // FaceRef cannot express them — say so up front.
                row["kind"] = "other"
                row["referenceable"] = false
            }
            if let name = names[info.index], let encoded = jsonObject(name) {
                row["name"] = encoded
            }
            return row
        }
        return .ok([
            "body": context.body.id.raw.uuidString,
            "count": rows.count,
            "faces": rows,
            "message": "Indices feed feature.shell/deleteFace/replaceFace. "
                     + "kind \"other\" faces are listed but not referenceable.",
        ])
    }

    /// feature.fillet / feature.chamfer: mint real EdgeRefs — mesh-side
    /// signature for the fallback, EdgeName for identity — and record the
    /// node through the same path as a hand-picked blend, so the feature
    /// replays identically.
    private func execBlend(body bodyID: BodyID, isFillet: Bool, amount: Double,
                           edgeIndices: [Int],
                           on viewModel: EditorViewModel) async -> AgentResponse {
        let session = viewModel.session
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(bodyID, session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        let adjacency = OCCTKernel.edgeFaceAdjacency(context.brep)
        let known = Set(adjacency.map(\.edge))
        for index in edgeIndices where !known.contains(index) {
            return .failure(404, "Not Found", error: "unknown_edge",
                            message: "No blendable kernel edge \(index) on "
                                   + "'\(context.body.name)'. GET /v1/edges?body=… for the list.")
        }
        let names = freshNames(for: context.body, session)
        let edgeNames = ElementNaming.edgeNames(adjacency: adjacency, names: names)

        // Signatures come from the mesh side, exactly as an interactive pick
        // would mint them — inverse-mapped through the same nearest-edge
        // matching. All-or-nothing: a ref without a signature could not fall
        // back if its name later misses.
        let tolerance = OCCTKernel.matchTolerance(for: context.brep)
        let wanted = Set(edgeIndices)
        var signatureByEdge: [Int: EdgeSignature] = [:]
        for edge in EdgeTopology.selectableEdges(from: context.body.render) {
            let mid = edge.midpoint
            guard let index = edge.kernelEdge ?? OCCTKernel.nearestEdgeIndex(
                context.brep,
                to: SIMD3(Double(mid.x), Double(mid.y), Double(mid.z)),
                tolerance: tolerance),
                wanted.contains(index), signatureByEdge[index] == nil
            else { continue }
            signatureByEdge[index] = EdgeTopology.signature(of: edge)
            if signatureByEdge.count == wanted.count { break }
        }
        let ref = bodyRef(bodyID, session)
        var refs: [EdgeRef] = []
        for index in edgeIndices {
            guard let signature = signatureByEdge[index] else {
                return .failure(409, "Conflict", error: "unaddressable_edge",
                                message: "Kernel edge \(index) has no mesh-side "
                                       + "signature to fall back on — pick a different "
                                       + "edge from /v1/edges.")
            }
            refs.append(EdgeRef(body: ref, signature: signature,
                                faceNames: edgeNames[index]))
        }
        let node = FeatureNode(
            name: isFillet ? "Fillet" : "Chamfer",
            kind: isFillet
                ? .fillet(body: ref, edges: refs, radius: Expr(value: amount))
                : .chamfer(body: ref, edges: refs, setback: Expr(value: amount)),
            outputBodyIDs: [bodyID])
        return await record(node, on: viewModel)
    }

    /// feature.shell: open faces by kernel index, minted into FaceRefs with
    /// both signature and name.
    private func execShell(body bodyID: BodyID, thickness: Double,
                           openFaces: [Int], corner: ShellCorner?,
                           on viewModel: EditorViewModel) async -> AgentResponse {
        let session = viewModel.session
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(bodyID, session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        let ref = bodyRef(bodyID, session)
        let refs: [FaceRef]
        switch mintFaceRefs(openFaces, context: context, bodyRef: ref, session) {
        case let .ok(minted): refs = minted
        case let .reply(reply): return reply
        }
        let node = FeatureNode(
            name: "Shell",
            kind: .shell(body: ref, openFaces: refs,
                         thickness: Expr(value: thickness), corner: corner),
            outputBodyIDs: [bodyID])
        return await record(node, on: viewModel)
    }

    /// The direct-modeling single-face ops (push/pull, move/scale/rotate face)
    /// share this: resolve the identity context, mint a real FaceRef for the
    /// one kernel face index, and record a node the `kind` closure builds from
    /// it. Same face-minting as delete/replace-face; `outputBodyIDs:[bodyID]`
    /// because these modify the body in place.
    private func execSingleFace(body bodyID: BodyID, face: Int, name: String,
                                on viewModel: EditorViewModel,
                                _ kind: (FaceRef) -> FeatureKind) async -> AgentResponse {
        let session = viewModel.session
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(bodyID, session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        let ref = bodyRef(bodyID, session)
        let refs: [FaceRef]
        switch mintFaceRefs([face], context: context, bodyRef: ref, session) {
        case let .ok(minted): refs = minted
        case let .reply(reply): return reply
        }
        return await record(FeatureNode(name: name, kind: kind(refs[0]),
                                  outputBodyIDs: [bodyID]), on: viewModel)
    }

    /// feature.deleteFace: remove the named kernel faces and let OCCT heal
    /// over them (spec §4.16) — recorded through the same graph path as the
    /// interactive tool.
    private func execDeleteFace(body bodyID: BodyID, faces: [Int],
                                on viewModel: EditorViewModel) async -> AgentResponse {
        let session = viewModel.session
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(bodyID, session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        let ref = bodyRef(bodyID, session)
        let refs: [FaceRef]
        switch mintFaceRefs(faces, context: context, bodyRef: ref, session) {
        case let .ok(minted): refs = minted
        case let .reply(reply): return reply
        }
        return await record(FeatureNode(
            name: "Delete Face",
            kind: .deleteFace(body: ref, faces: refs),
            outputBodyIDs: [bodyID]), on: viewModel)
    }

    /// feature.draftFace: taper an existing face about its intersection with a
    /// world neutral plane (spec: Draft). Recorded as a graph node,
    /// so it replays and shows in History like every other feature.
    private func execDraftFace(body bodyID: BodyID, face: Int,
                               neutralOrigin: SIMD3<Double>,
                               neutralNormal: SIMD3<Double>,
                               degrees: Double,
                               on viewModel: EditorViewModel) async -> AgentResponse {
        let session = viewModel.session
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(bodyID, session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        let ref = bodyRef(bodyID, session)
        let refs: [FaceRef]
        switch mintFaceRefs([face], context: context, bodyRef: ref, session) {
        case let .ok(minted): refs = minted
        case let .reply(reply): return reply
        }
        return await record(FeatureNode(
            name: "Draft Face",
            kind: .draftFace(face: refs[0],
                             neutralOrigin: PointWrapper(neutralOrigin),
                             neutralNormal: PointWrapper(neutralNormal),
                             angle: Expr(value: degrees)),
            outputBodyIDs: [bodyID]), on: viewModel)
    }

    /// feature.replaceFace: extend/trim one face onto a world plane
    /// (spec §4.12). The target is a plane, not a ref — the same v1
    /// limitation the interactive tool has, for the same reason.
    private func execReplaceFace(body bodyID: BodyID, face: Int,
                                 targetOrigin: SIMD3<Double>,
                                 targetNormal: SIMD3<Double>, flip: Bool,
                                 on viewModel: EditorViewModel) async -> AgentResponse {
        let session = viewModel.session
        let context: (body: Body, brep: BRepHandle)
        switch identityContext(bodyID, session) {
        case let .ok(body, brep): context = (body, brep)
        case let .reply(reply): return reply
        }
        let ref = bodyRef(bodyID, session)
        let refs: [FaceRef]
        switch mintFaceRefs([face], context: context, bodyRef: ref, session) {
        case let .ok(minted): refs = minted
        case let .reply(reply): return reply
        }
        return await record(FeatureNode(
            name: "Replace Face",
            kind: .replaceFace(face: refs[0],
                               targetOrigin: PointWrapper(targetOrigin),
                               targetNormal: PointWrapper(targetNormal),
                               flip: flip),
            outputBodyIDs: [bodyID]), on: viewModel)
    }

    /// feature.rotateAroundAxis: rotate whole bodies (or copies), planar faces,
    /// or edges about a world axis. Parametric bodies record a
    /// `.rotateAroundAxis(design:)` history step; imported bodies apply direct
    /// commands in the same undo step.
    private func execRotateAroundAxis(
        bodyIDs: [BodyID],
        faces: [RotateAroundAxisTarget],
        edges: [RotateAroundAxisTarget],
        axisPoint: SIMD3<Double>,
        axisDirection: SIMD3<Double>,
        angleDegrees: Double,
        copy: Bool,
        on viewModel: EditorViewModel
    ) async -> AgentResponse {
        let session = viewModel.session
        var allBodyIDs: [BodyID] = []
        for id in bodyIDs + faces.map(\.bodyID) + edges.map(\.bodyID) {
            if !allBodyIDs.contains(id) { allBodyIDs.append(id) }
        }
        if let bad = missingBody(allBodyIDs, session) { return bad }

        let bodySet = Set(bodyIDs)
        let activeFaces = faces.filter { !bodySet.contains($0.bodyID) }
        let activeEdges = edges.filter { !bodySet.contains($0.bodyID) }

        var paramBodyRefs: [BodyRef] = []
        var directBodyIDs: [BodyID] = []
        for id in bodyIDs {
            if session.producer(of: id) != nil {
                paramBodyRefs.append(bodyRef(id, session))
            } else {
                directBodyIDs.append(id)
            }
        }

        var paramFaceRefs: [FaceRef] = []
        var directFacesByBody: [BodyID: [MixedPick.FaceItem]] = [:]
        for target in activeFaces {
            let context: (body: Body, brep: BRepHandle)
            switch identityContext(target.bodyID, session) {
            case let .ok(body, brep): context = (body, brep)
            case let .reply(reply): return reply
            }
            let bRef = bodyRef(target.bodyID, session)
            let minted: [FaceRef]
            switch mintFaceRefs([target.index], context: context, bodyRef: bRef, session) {
            case let .ok(refs): minted = refs
            case let .reply(reply): return reply
            }
            guard minted[0].signature.kind == .planar else {
                return .failure(409, "Conflict", error: "non_planar_face",
                                message: "Kernel face \(target.index) on '\(context.body.name)' is not planar.")
            }
            if session.producer(of: target.bodyID) != nil {
                paramFaceRefs.append(minted[0])
            } else {
                let channel = OCCTKernel.renderMeshFaceChannel(from: context.brep)
                var triangles: [Int] = []
                if channel.count == context.body.render.triangleCount {
                    triangles = channel.enumerated().compactMap { $0.element == UInt32(target.index) ? $0.offset : nil }
                }
                if triangles.isEmpty {
                    let planar = FaceTopology.enumerateFaces(in: context.body.render).planar
                    let targetNormal = simd_normalize(minted[0].signature.normal)
                    triangles = planar
                        .filter { simd_dot(simd_normalize(SIMD3<Double>($0.normal)), targetNormal) > 0.9 }
                        .min {
                            simd_length_squared(KernelOps.faceCentroidPoint($0) - minted[0].signature.centroid)
                                < simd_length_squared(KernelOps.faceCentroidPoint($1) - minted[0].signature.centroid)
                        }?.triangles ?? []
                }
                guard !triangles.isEmpty else {
                    return .failure(409, "Conflict", error: "unaddressable_face",
                                    message: "Could not locate kernel face \(target.index) triangles on '\(context.body.name)'.")
                }
                directFacesByBody[target.bodyID, default: []].append(MixedPick.FaceItem(
                    bodyID: context.body.id,
                    meshRevision: context.body.meshRevision,
                    triangles: triangles
                ))
            }
        }

        var paramEdgeRefs: [EdgeRef] = []
        var directEdgesByBody: [BodyID: [MixedPick.EdgeItem]] = [:]
        for target in activeEdges {
            let context: (body: Body, brep: BRepHandle)
            switch identityContext(target.bodyID, session) {
            case let .ok(body, brep): context = (body, brep)
            case let .reply(reply): return reply
            }
            let adjacency = OCCTKernel.edgeFaceAdjacency(context.brep)
            let known = Set(adjacency.map(\.edge))
            guard known.contains(target.index) else {
                return .failure(404, "Not Found", error: "unknown_edge",
                                message: "No kernel edge \(target.index) on '\(context.body.name)'. GET /v1/edges?body=… for the list.")
            }
            let available = EdgeTopology.selectableEdges(from: context.body.render)
            let tolerance = OCCTKernel.matchTolerance(for: context.brep)
            var matched = available.filter { $0.kernelEdge == target.index }
            if matched.isEmpty {
                for edge in available {
                    let mid = edge.midpoint
                    if OCCTKernel.nearestEdgeIndex(
                        context.brep,
                        to: SIMD3(Double(mid.x), Double(mid.y), Double(mid.z)),
                        tolerance: tolerance
                    ) == target.index {
                        matched.append(edge)
                    }
                }
            }
            guard let leadEdge = matched.first else {
                return .failure(409, "Conflict", error: "unaddressable_edge",
                                message: "Kernel edge \(target.index) has no mesh-side signature — pick a different edge from /v1/edges.")
            }
            if session.producer(of: target.bodyID) != nil {
                let names = freshNames(for: context.body, session)
                let edgeNames = ElementNaming.edgeNames(adjacency: adjacency, names: names)
                let bRef = bodyRef(target.bodyID, session)
                paramEdgeRefs.append(EdgeRef(
                    body: bRef,
                    signature: EdgeTopology.signature(of: leadEdge),
                    faceNames: edgeNames[target.index]
                ))
            } else {
                directEdgesByBody[target.bodyID, default: []].append(MixedPick.EdgeItem(
                    bodyID: context.body.id,
                    meshRevision: context.body.meshRevision,
                    edges: matched
                ))
            }
        }

        let title = "Rotate Around Axis"
        let hasParametric = !paramBodyRefs.isEmpty || !paramFaceRefs.isEmpty || !paramEdgeRefs.isEmpty
        let paramCopy = copy && paramFaceRefs.isEmpty && paramEdgeRefs.isEmpty
        let outputIDs: [BodyID] = hasParametric
            ? (paramCopy ? paramBodyRefs.map { _ in BodyID() } : [BodyID()])
            : []

        var docForNames = session.document
        if hasParametric && paramCopy, var placeholder = docForNames.bodies.first {
            var taken = Set(docForNames.bodies.map(\.name))
            if taken.insert(title).inserted {
                placeholder.name = title
                docForNames.bodies.append(placeholder)
            }
            for outID in outputIDs {
                let paramName = docForNames.newBodyName(for: outID, taken: taken)
                taken.insert(paramName)
                placeholder.name = paramName
                docForNames.bodies.append(placeholder)
            }
        }

        var directCommands: [DocumentCommand] = []
        var producedDirect: [BodyID] = []
        var changedDirect: [BodyID] = []
        var directWarning: String?

        if copy {
            for id in directBodyIDs {
                guard let source = session.document.body(with: id) else { continue }
                let payload = RotateAroundAxisBuild.BodyCopyPayload.make(
                    from: source,
                    copyName: docForNames.uniqueBodyName(base: source.name),
                    revision: docForNames.nextRevision(),
                    point: axisPoint,
                    direction: axisDirection,
                    angleDegrees: angleDegrees
                )
                docForNames.bodies.append(payload.body)
                directCommands.append(AddBodyCommand(body: payload.body, title: title))
                producedDirect.append(payload.body.id)
            }
        } else if !directBodyIDs.isEmpty {
            var beforeTransforms: [BodyID: Transform3D] = [:]
            var afterTransforms: [BodyID: Transform3D] = [:]
            for id in directBodyIDs {
                guard let body = session.document.body(with: id) else { continue }
                beforeTransforms[id] = body.transform
                afterTransforms[id] = RotateAroundAxisBuild.rotateTransform(
                    body.transform,
                    point: axisPoint,
                    direction: axisDirection,
                    angleDegrees: angleDegrees
                )
                changedDirect.append(id)
            }
            if !afterTransforms.isEmpty {
                directCommands.append(TransformBodiesCommand(
                    title: title,
                    before: beforeTransforms,
                    after: afterTransforms
                ))
            }
        }

        var directDeformIDs: [BodyID] = []
        for id in Array(directFacesByBody.keys) + Array(directEdgesByBody.keys) {
            if !directDeformIDs.contains(id) { directDeformIDs.append(id) }
        }
        for bodyID in directDeformIDs {
            guard let beforeBody = session.document.body(with: bodyID) else { continue }
            let result = RotateAroundAxisBuild.applyToBody(
                body: beforeBody,
                faces: directFacesByBody[bodyID] ?? [],
                edges: directEdgesByBody[bodyID] ?? [],
                axisPoint: axisPoint,
                axisDirection: axisDirection,
                angleDegrees: angleDegrees
            )
            switch result {
            case .exact(let handle, let warning):
                if let warning, directWarning == nil { directWarning = warning }
                var afterBody = beforeBody
                afterBody.primitive = nil
                guard afterBody.adoptBRep(handle) else {
                    return .failure(422, "Unprocessable Entity", error: "rotate_failed",
                                    message: "Could not build the rotated geometry.")
                }
                directCommands.append(ReplaceBodyCommand(title: title, before: beforeBody, after: afterBody))
                changedDirect.append(bodyID)
            case .mesh(let mesh, let warning):
                if let warning, directWarning == nil { directWarning = warning }
                let afterBody = Body(
                    id: beforeBody.id,
                    name: beforeBody.name,
                    transform: beforeBody.transform,
                    primitive: nil,
                    euclidMesh: mesh,
                    revision: beforeBody.meshRevision
                ).keepingAppearance(of: beforeBody)
                directCommands.append(ReplaceBodyCommand(title: title, before: beforeBody, after: afterBody))
                changedDirect.append(bodyID)
            case .failure(let message):
                return .failure(422, "Unprocessable Entity", error: "rotate_failed", message: message)
            }
        }

        if hasParametric {
            let design = RotateAroundAxisDesign(
                bodies: paramBodyRefs,
                faces: paramFaceRefs,
                edges: paramEdgeRefs,
                axisPoint: axisPoint,
                axisDirection: axisDirection,
                angle: Expr(value: angleDegrees),
                copy: paramCopy
            )
            let node = FeatureNode(
                name: title,
                kind: .rotateAroundAxis(design: design),
                outputBodyIDs: outputIDs
            )
            return await record(node, extra: directCommands, on: viewModel)
        }

        if !directCommands.isEmpty {
            session.perform(directCommands.count == 1
                ? directCommands[0]
                : CompositeCommand(title: title, commands: directCommands))
        }
        var payload: [String: Any] = [
            "feature": title,
            "producedBodyIDs": producedDirect.map(\.raw.uuidString),
            "changedBodyIDs": changedDirect.map(\.raw.uuidString),
            "removedBodyIDs": [String](),
            "undoSteps": directCommands.isEmpty ? 0 : 1,
        ]
        if let directWarning {
            payload["warning"] = directWarning
        }
        return await execOK(viewModel, payload)
    }

    /// Mint real FaceRefs (signature + name) for kernel face indices — the
    /// shared back half of shell / deleteFace / replaceFace over exec.
    private enum MintedRefs {
        case ok([FaceRef])
        case reply(AgentResponse)
    }

    private func mintFaceRefs(_ indices: [Int],
                              context: (body: Body, brep: BRepHandle),
                              bodyRef ref: BodyRef,
                              _ session: DocumentSession) -> MintedRefs {
        // KERNEL-SIDE minting: signatures come from the brep's own face
        // geometry (never stale, never misaligned — the mesh-table channel
        // served wrong indices for assigned-render bodies), and names ride
        // along only when the retained maps are fresh.
        let infos = Dictionary(uniqueKeysWithValues:
            OCCTKernel.faceInfo(context.brep).map { ($0.index, $0) })
        let names = freshNames(for: context.body, session)
        var refs: [FaceRef] = []
        for index in indices {
            guard let info = infos[index] else {
                return .reply(.failure(404, "Not Found", error: "unknown_face",
                                       message: "No kernel face \(index) on "
                                              + "'\(context.body.name)'. GET /v1/faces?body=… for the list."))
            }
            guard let signature = info.signature else {
                return .reply(.failure(409, "Conflict", error: "unreferenceable_face",
                                       message: "Kernel face \(index) is a surface kind a FaceRef "
                                              + "cannot express (torus/sphere/swept) — pick a planar "
                                              + "or cylindrical face from /v1/faces."))
            }
            refs.append(FaceRef(body: ref, creator: ref.producer,
                                role: .derived(index: 0), signature: signature,
                                elementName: names[index]))
        }
        return .ok(refs)
    }

    // MARK: - Geometry health (/v1/check — docs/FREECAD_PLAYBOOK.md D1)

    /// Deep validity report per body. Mesh-only bodies are reported as
    /// `meshOnly` rather than silently skipped — losing the brep somewhere in
    /// a chain is itself a finding, and /v1/state's `brep` flag alone won't
    /// tell you WHICH downstream check you can no longer run.
    private func check(bodyID: String?, runBOPCheck: Bool,
                       on viewModel: EditorViewModel) -> AgentResponse {
        let bodies = viewModel.session.document.bodies
        let targets: [Body]
        if let bodyID {
            guard let uuid = UUID(uuidString: bodyID),
                  let body = bodies.first(where: { $0.id.raw == uuid }) else {
                return execMissing("body", bodyID)
            }
            targets = [body]
        } else {
            targets = bodies
        }
        var invalid = 0
        let rows = targets.map { body -> [String: Any] in
            var row: [String: Any] = [
                "id": body.id.raw.uuidString,
                "name": body.name,
            ]
            if let brep = body.brep {
                let health = OCCTKernel.healthReportDictionary(
                    for: brep, runBOPCheck: runBOPCheck)
                if health["valid"] as? Bool != true { invalid += 1 }
                row["health"] = health
            } else {
                row["meshOnly"] = true
            }
            return row
        }
        return .ok([
            "checked": rows.count,
            "invalid": invalid,
            "bopCheckRequested": runBOPCheck,
            "bodies": rows,
        ])
    }

    // MARK: State snapshot

    /// What the agent can see. `selectionMeasurements` is the full set of
    /// readings for the selection; the bottom bar shows a subset of the same
    /// numbers (`visibleSelectionReadings`), so an agent and a person reading
    /// over its shoulder never disagree about what the model measures.
    private func snapshot(of viewModel: EditorViewModel) -> [String: Any] {
        let document = viewModel.session.document

        let bodies = document.bodies.map { body -> [String: Any] in
            [
                "id": body.id.raw.uuidString,
                "name": body.name,
                "hidden": body.isHidden,
                // Exact from the B-rep where there is one (the mesh reads
                // ~0.3% low on curved faces) — same number the info bar shows.
                "volumeMM3": MeasureKit.volume(of: body),
                // Whether this body is still analytic or has been flattened to
                // its tessellation — the distinction the OCCT port exists for.
                "brep": body.brep != nil,
                // World-space extent (mm), so a rebuild can be checked against a
                // reference part's envelope, not just its volume.
                "bounds": MeasureKit.boundingBox(bodies: [body]).map {
                    [[$0.min.x, $0.min.y, $0.min.z], [$0.max.x, $0.max.y, $0.max.z]]
                } ?? [],
            ]
        }

        let measurements = viewModel.selectionMeasurements.map {
            ["label": $0.label, "value": $0.value]
        }

        var state: [String: Any] = [
            "document": documentName ?? "(unnamed)",
            "mode": Self.modeName(viewModel.mode),
            "platform": AgentRouter.platformName,
            "selection": viewModel.selection.map(\.raw.uuidString),
            "selectedSketchEntities": viewModel.selectedSketchEntityIDs.count,
            "bodies": bodies,
            "sketchCount": document.sketches.count,
            "featureCount": document.features.nodes.count,
            "canUndo": viewModel.session.undoStack.canUndo,
            "canRedo": viewModel.session.undoStack.canRedo,
            "measurements": measurements,
            "commandSearchActive": viewModel.commandSearchActive,
        ]
        if let title = viewModel.session.undoStack.undoTitle { state["undoTitle"] = title }
        // The deviation preview while it is on or measuring — whether an
        // assistant turned it on or a person did, the numbers are here.
        if viewModel.deviationPreview != nil || viewModel.deviationPreviewComputing {
            var preview: [String: Any] = ["active": viewModel.deviationPreview != nil,
                                          "computing": viewModel.deviationPreviewComputing]
            if let dp = viewModel.deviationPreview {
                preview["reference"] = dp.reference.raw.uuidString
                preview["model"] = dp.model.raw.uuidString
                preview["toleranceMM"] = dp.toleranceMM
                preview["maxMM"] = dp.maxMM
                for (key, value) in dp.stats.wire { preview[key] = value }
            }
            state["deviationPreview"] = preview
        }
        // Items Manager folders (spec §11): the tree as the panel shows it.
        state["itemFolders"] = document.itemFolders.map { folder -> [String: Any] in
            [
                "id": folder.id.raw.uuidString,
                "name": folder.name,
                "parent": folder.parentID.map { $0.raw.uuidString } ?? "",
                "members": folder.members.map { key -> [String: String] in
                    switch key {
                    case .body(let id): return ["kind": "body", "id": id.raw.uuidString]
                    case .sketch(let id): return ["kind": "sketch", "id": id.raw.uuidString]
                    case .plane(let id): return ["kind": "plane", "id": id.raw.uuidString]
                    case .axis(let id): return ["kind": "axis", "id": id.raw.uuidString]
                    case .image(let id): return ["kind": "image", "id": id.raw.uuidString]
                    }
                },
            ]
        }
        if let error = viewModel.errorMessage { state["error"] = error }
        // Per-feature replay failures — the same signal the History badges
        // render. `error` above is the one-shot interactive alert; this is the
        // persistent graph state, so an agent that drove the UI (not /v1/exec)
        // can still see WHICH feature failed without a second channel.
        let evalErrors = viewModel.session.lastEvalErrors
        if !evalErrors.isEmpty {
            state["evalErrors"] = document.features.nodes.compactMap { node -> [String: String]? in
                guard let err = evalErrors[node.id] else { return nil }
                return [
                    "featureID": node.id.raw.uuidString,
                    "feature": node.name,
                    "error": String(describing: err),
                ]
            }
        }
        let evalWarnings = viewModel.session.lastEvalWarnings
        if !evalWarnings.isEmpty {
            state["evalWarnings"] = document.features.nodes.compactMap { node -> [String: String]? in
                guard let warning = evalWarnings[node.id] else { return nil }
                return [
                    "featureID": node.id.raw.uuidString,
                    "feature": node.name,
                    "warning": warning,
                ]
            }
        }
        return state
    }

    /// Case name only, derived rather than switched.
    ///
    /// `EditorMode` has north of twenty cases and gains more with every tool;
    /// a hand-written switch here would be a second list to forget to update,
    /// and its failure mode is reporting a stale mode name — which is worse
    /// than useless to an agent deciding what to do next. `String(describing:)`
    /// cannot go stale.
    static func modeName(_ mode: EditorMode) -> String {
        let described = String(describing: mode)
        return described.split(separator: "(").first.map(String.init) ?? described
    }
}

