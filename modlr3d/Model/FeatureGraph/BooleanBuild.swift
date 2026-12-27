//
//  BooleanBuild.swift
//  modlr3d
//
//  The one boolean computation that the feature replay and the live Union,
//  Subtract and Intersect tool share, so preview, commit and replay agree.
//

import Euclid
import Foundation

/// The shared core: one (target, tools, kind) step, and the several-body step
/// a `BooleanDesign` describes. Reads nothing but its arguments.
nonisolated enum BooleanCore {
    /// A body as a boolean reads it: geometry, face table and kernel names.
    struct Operand {
        var body: Body
        var table: FaceTable?
        var names: [Int: ElementName]

        init(body: Body, table: FaceTable? = nil, names: [Int: ElementName] = [:]) {
            self.body = body
            self.table = table
            self.names = names
        }
    }

    struct Output {
        var body: Body
        /// The exact solid, nil when the mesh fallback built it.
        var handle: BRepHandle?
        var names: [Int: ElementName]
        /// What the face table is propagated from.
        var inputTables: [FaceTable]
        var usedMesh: Bool { handle == nil }
    }

    enum Failure: Error {
        /// Nothing left. Carries the error a one-target step reports, which
        /// is what it reported before several-body steps existed.
        case empty(FeatureError)
        case failed(FeatureError)
        case cancelled

        var featureError: FeatureError? {
            switch self {
            case let .empty(error), let .failed(error): return error
            case .cancelled: return nil
            }
        }
    }

    /// The bridge's refusal when a boolean leaves no solid at all.
    static let noSolidDetail = "the operation leaves no solid"

    /// `target` combined with every tool in turn: OCCT first (one group
    /// operation for union/subtract of several tools when that works), the
    /// mesh only when an operand has no exact solid.
    static func step(
        _ kind: BooleanKind,
        target: Operand,
        tools: [Operand],
        resultID: BodyID,
        operation: FeatureID,
        next nextRevision: () -> UInt64,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> Result<Output, Failure> {
        var acc = target.body
        var inputTables: [FaceTable] = target.table.map { [$0] } ?? []
        // The running result's kernel-face names, re-derived through each
        // tool's ancestry. The mesh fallback clears them.
        var accNames = target.names
        var accHandle: BRepHandle?

        var didComposeMultiTool = false
        if tools.count >= 2, kind == .union || kind == .subtract {
            let distinctIDs = Set(tools.map(\.body.id))
            if distinctIDs.count == tools.count, !distinctIDs.contains(target.body.id) {
                switch OCCTKernel.composedBooleanResultWithAncestry(
                    kind, target: target.body, tools: tools.map(\.body)) {
                case let .success((outcome, ancestry)):
                    var body = Body(
                        id: resultID, name: target.body.name, transform: .identity,
                        primitive: nil, euclidMesh: Euclid.Mesh([]), revision: nextRevision())
                    if body.adoptBRep(outcome.handle) {
                        inputTables += tools.compactMap(\.table)
                        acc = body
                        accHandle = outcome.handle
                        accNames = ElementNaming.composeNames(
                            operation: operation, ancestry: ancestry,
                            inputNames: [accNames] + tools.map(\.names))
                        didComposeMultiTool = true
                    }
                case .failure:
                    // A single group operation intersects the tools with each
                    // other too, so coincident or tangent tool pairs can fail
                    // as a group when each hop would succeed. The per-tool
                    // loop still surfaces a failing hop.
                    break
                case nil:
                    break
                }
            }
        }

        if !didComposeMultiTool {
            for tool in tools {
                if isCancelled() { return .failure(.cancelled) }
                if let t = tool.table { inputTables.append(t) }
                let operand = acc

                // OCCT first, the mesh only if it declines: with two exact
                // operands the mesh result would be thrown away anyway, and
                // it costs seconds where OCCT takes a millisecond.
                var next: Body?
                switch OCCTKernel.composedBooleanResultWithAncestry(kind, target: operand, tool: tool.body) {
                case let .success((outcome, ancestry)):
                    var body = Body(
                        id: resultID, name: target.body.name, transform: .identity,
                        primitive: nil, euclidMesh: Euclid.Mesh([]), revision: nextRevision())
                    if body.adoptBRep(outcome.handle) {
                        next = body
                        accHandle = outcome.handle
                        accNames = ElementNaming.composeNames(
                            operation: operation, ancestry: ancestry,
                            inputNames: [accNames, tool.names])
                    }
                case let .failure(error):
                    // OCCT owned this boolean and failed for cause. Falling
                    // back to the mesh here silently dropped the exact solid
                    // for good; surface the failure instead.
                    let featureError = FeatureError.kernelFailure("boolean: \(error.message)")
                    if error == .kernelRefused(noSolidDetail) { return .failure(.empty(featureError)) }
                    if isCancelled() { return .failure(.cancelled) }
                    return .failure(.failed(featureError))
                case nil:
                    break  // an operand is mesh-only: the mesh owns it
                }
                if next == nil {
                    accNames = [:]
                    accHandle = nil
                    let mesh = KernelOps.boolean(kind, target: acc, tool: tool.body, isCancelled: isCancelled)
                    if isCancelled() { return .failure(.cancelled) }
                    guard !mesh.polygons.isEmpty else { return .failure(.empty(.emptyGeometry)) }
                    next = Body(
                        id: resultID, name: target.body.name, transform: .identity,
                        primitive: nil, euclidMesh: mesh, revision: nextRevision())
                }
                guard let resolved = next else { return .failure(.empty(.emptyGeometry)) }
                acc = resolved
            }
        }
        return .success(Output(body: acc, handle: accHandle, names: accNames, inputTables: inputTables))
    }

    /// The face table of `output`, with its kernel names attached.
    static func table(of output: Output, kind: BooleanKind, naming: TopoNaming) -> FaceTable {
        var table = naming.propagate(inputs: output.inputTables, output: output.body, op: .boolean(kind))
        if let handle = output.handle, !output.names.isEmpty {
            table = ElementNaming.attach(
                output.names, to: table,
                channel: OCCTKernel.renderMeshFaceChannel(from: handle))
        }
        return table
    }

    struct DesignResult {
        /// Index into the targets this result stands for.
        var targetIndex: Int
        var output: Output
        /// Nil when no naming was given.
        var table: FaceTable?
    }

    /// The several-body step of a `BooleanDesign`. Union joins every target
    /// and tool into one result for the first target. Subtract and Intersect
    /// give one result per target (a target left with nothing has none), or
    /// `.empty` when no target keeps any geometry. `resultIDs` holds one id
    /// per result slot: one for Union, one per target otherwise.
    static func design(
        _ kind: BooleanKind,
        targets: [Operand],
        tools: [Operand],
        resultIDs: [BodyID],
        operation: FeatureID,
        naming: TopoNaming?,
        next nextRevision: () -> UInt64,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> Result<[DesignResult], Failure> {
        let all = targets + tools
        guard Set(all.map(\.body.id)).count == all.count else {
            return .failure(.failed(.brokenRef("boolean reads a body twice")))
        }
        guard let first = targets.first else {
            return .failure(.failed(.brokenRef("boolean has no target")))
        }
        func tabled(_ output: Output, _ index: Int, _ kind: BooleanKind) -> DesignResult {
            DesignResult(targetIndex: index, output: output,
                         table: naming.map { table(of: output, kind: kind, naming: $0) })
        }

        if kind == .union {
            guard all.count >= 2 else {
                return .failure(.failed(.brokenRef("union needs two bodies")))
            }
            guard let id = resultIDs.first else {
                return .failure(.failed(.brokenRef("boolean has no output BodyID")))
            }
            return step(.union, target: first, tools: Array(all.dropFirst()), resultID: id,
                        operation: operation, next: nextRevision, isCancelled: isCancelled)
                .map { [tabled($0, 0, .union)] }
        }

        guard !tools.isEmpty else {
            return .failure(.failed(.brokenRef("boolean has no tool")))
        }
        guard resultIDs.count >= targets.count else {
            return .failure(.failed(.brokenRef("boolean has too few output BodyIDs")))
        }
        // Intersect keeps what a target shares with the tools taken together.
        var cutters = tools
        if kind == .intersect, tools.count > 1 {
            switch step(.union, target: tools[0], tools: Array(tools.dropFirst()),
                        resultID: tools[0].body.id, operation: operation,
                        next: nextRevision, isCancelled: isCancelled) {
            case let .success(joined):
                cutters = [Operand(body: joined.body,
                                   table: naming.map { table(of: joined, kind: .union, naming: $0) },
                                   names: joined.handle == nil ? [:] : joined.names)]
            case let .failure(.empty(error)):
                return .failure(.failed(error))
            case let .failure(failure):
                return .failure(failure)
            }
        }

        var results: [DesignResult] = []
        var lastEmpty: FeatureError = .emptyGeometry
        for (index, target) in targets.enumerated() {
            if isCancelled() { return .failure(.cancelled) }
            switch step(kind, target: target, tools: cutters, resultID: resultIDs[index],
                        operation: operation, next: nextRevision, isCancelled: isCancelled) {
            case let .success(output):
                results.append(tabled(output, index, kind))
            case let .failure(.empty(error)):
                lastEmpty = error
            case let .failure(failure):
                return .failure(failure)
            }
        }
        guard !results.isEmpty else { return .failure(.empty(lastEmpty)) }
        return .success(results)
    }
}

/// The live tool's entry point to the same computation the replay runs.
nonisolated enum BooleanBuild {
    struct Request: Sendable {
        var kind: BooleanKind
        /// For Union, every body to join; `tools` stays empty.
        var targets: [Body]
        var tools: [Body]
        var keepTargets: Bool
        /// The ids results get when `keepTargets`: one for Union, one per
        /// target otherwise, in target order.
        var copyIDs: [BodyID]
    }

    enum Outcome {
        /// Results in target order. A target left with nothing has none.
        case bodies([Body], usedMesh: Bool)
        case empty
        case failed(String)
        case cancelled
    }

    /// Runs on whatever thread calls it, under that thread's OCCT cancel
    /// token (`OCCTKernel.withCancelToken`). The bodies' B-reps are read in
    /// place: pass copies when the document may touch them meanwhile.
    static func run(_ request: Request, isCancelled: @escaping @Sendable () -> Bool) -> Outcome {
        guard !isCancelled() else { return .cancelled }
        let resultIDs: [BodyID]
        if request.keepTargets {
            resultIDs = request.copyIDs
        } else {
            resultIDs = request.kind == .union
                ? Array(request.targets.prefix(1).map(\.id))
                : request.targets.map(\.id)
        }
        let outcome = BooleanCore.design(
            request.kind,
            targets: request.targets.map { BooleanCore.Operand(body: $0) },
            tools: request.tools.map { BooleanCore.Operand(body: $0) },
            resultIDs: resultIDs, operation: FeatureID(), naming: nil,
            next: { 0 }, isCancelled: isCancelled)
        if isCancelled() { return .cancelled }
        switch outcome {
        case .failure(.cancelled):
            return .cancelled
        case .failure(.empty):
            return .empty
        case let .failure(.failed(error)):
            return .failed(message(for: error, kind: request.kind))
        case let .success(results):
            var bodies: [Body] = []
            var usedMesh = false
            for result in results {
                let target = request.targets[result.targetIndex]
                if result.output.usedMesh {
                    usedMesh = true
                    // A mesh result that opens a closed target is refused,
                    // as the one-target tool does.
                    let before = target.euclidMesh().transformed(by: target.transform.euclid)
                    if MeshSeamKit.boolean(result.output.body.euclidMesh(), opened: before) {
                        return .failed(MeshSeamKit.refusalMessage(for: target.name))
                    }
                }
                bodies.append(result.output.body)
            }
            if request.kind == .union, let joined = results.first?.output.handle,
               !hangsTogether(joined, of: request.targets) {
                return .failed(apartMessage)
            }
            return .bodies(bodies, usedMesh: usedMesh)
        }
    }

    static var apartMessage: String { L("The bodies don't all touch, so they can't be joined into one") }

    /// Bodies that all hang together lose at least one solid per join. The
    /// inputs' own counts matter: a body can already be several solids.
    static func hangsTogether(_ joined: BRepHandle, of bodies: [Body]) -> Bool {
        let before = bodies.compactMap(\.brep).reduce(0) { $0 + OCCTKernel.solidCount($1) }
        return OCCTKernel.solidCount(joined) <= before - (bodies.count - 1)
    }

    private static func message(for error: FeatureError, kind: BooleanKind) -> String {
        switch error {
        case let .kernelFailure(detail), let .brokenRef(detail):
            return L("The \(LKey(kind.rawValue)) failed: \(detail)")
        case .emptyGeometry:
            return L("The \(LKey(kind.rawValue)) operation produced no geometry — the bodies may not overlap.")
        }
    }
}
