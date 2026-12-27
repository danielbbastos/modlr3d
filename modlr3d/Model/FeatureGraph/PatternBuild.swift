//
//  PatternBuild.swift
//  modlr3d
//
//  A pattern with a result (Union, Subtract, Intersect): the originals and
//  every copy combined with the picked bodies in one boolean. The replay and
//  the live Linear Pattern tool both build it here, so they agree.
//

import Euclid
import Foundation
import simd

nonisolated enum PatternBuild {

    // MARK: Outputs

    /// The bodies a pattern step with `result` leaves: Union one (the first
    /// target, or the first source when it has none), Subtract and Intersect
    /// one per target, in order.
    static func resultIDs(sources: [BodyID], result: BooleanIntent) -> [BodyID] {
        let targets = result.resolvedTargets.map(\.bodyID)
        switch result.op {
        case .newBody: return []
        case .union: return (targets.first ?? sources.first).map { [$0] } ?? []
        case .subtract, .intersect: return targets
        }
    }

    /// A pattern step's output ids after an edit. New Body to New Body keeps
    /// each surviving copy's id (`replacing` is the old source the first new
    /// one stands in for); from a result there are no copies to carry on.
    static func editedOutputs(
        oldSpec: PatternSpec, oldSources: [BodyID], oldOutputs: [BodyID], oldResult: BooleanIntent?,
        newSpec: PatternSpec, newSources: [BodyID], newResult: BooleanIntent?, replacing: BodyID? = nil
    ) -> [BodyID] {
        if let newResult { return resultIDs(sources: newSources, result: newResult) }
        var sources = oldSources
        if let replacing, let first = newSources.first, let i = sources.firstIndex(of: replacing),
           !sources.contains(first) {
            sources[i] = first
        }
        return PatternKit.remappedOutputIDs(
            oldSpec: oldSpec, oldSources: sources, oldOutputs: oldResult == nil ? oldOutputs : [],
            newSpec: newSpec, newSources: newSources)
    }

    /// `result` as a step records it: New Body is nil.
    static func normalised(_ result: BooleanIntent?) -> BooleanIntent? {
        guard let result, result.op != .newBody else { return nil }
        return result
    }

    /// `ids` with those already in `recorded` first, in the order recorded.
    /// A Union's result wears its first body's id, so a body taken out and put
    /// back must not move it.
    static func recordedOrder(_ ids: [BodyID], _ recorded: [BodyID]) -> [BodyID] {
        recorded.filter(ids.contains) + ids.filter { !recorded.contains($0) }
    }

    // MARK: Operands

    /// A copy's kernel-face name. The index is negative so it can never equal
    /// one `ElementNaming.composeNames` mints, and it is keyed by grid
    /// position, so a copy keeps its names when a quantity changes.
    static func copyName(_ name: ElementName, key: SIMD3<Int>, operation: FeatureID) -> ElementName {
        ElementName(creator: operation,
                    source: .opFace(operation: operation, parents: [name],
                                    index: -(1 + key.x + key.y * 1000 + key.z * 1_000_000)))
    }

    /// The originals, then each original's copies in grid order. A copy is the
    /// original's solid and local mesh at another placement, under a fresh id.
    static func operands(
        sources: [BooleanCore.Operand],
        spec: PatternSpec,
        operation: FeatureID,
        copyTable: ((Body) -> FaceTable?)? = nil,
        isCancelled: () -> Bool = { false }
    ) -> [BooleanCore.Operand]? {
        let transforms = PatternKit.transforms(for: spec)
        let keys = PatternKit.gridKeys(for: spec)
        var out = sources
        for source in sources {
            let body = source.body
            let local = body.euclid ?? (body.brep == nil ? body.euclidMesh() : nil)
            for i in 1..<max(1, min(transforms.count, keys.count)) {
                if isCancelled() { return nil }
                var copy = Body(
                    id: BodyID(), name: body.name,
                    transform: FeatureGraph.composePatternTransform(transforms[i], base: body.transform),
                    render: body.render, edges: body.edges, revision: body.meshRevision)
                copy.euclid = local
                copy.brep = body.brep
                var names: [Int: ElementName] = [:]
                if body.brep != nil {
                    for (face, name) in source.names {
                        names[face] = copyName(name, key: keys[i], operation: operation)
                    }
                }
                out.append(BooleanCore.Operand(body: copy, table: copyTable?(copy), names: names))
            }
        }
        return out
    }

    /// The boolean of `instances` (originals and copies) with `targets`.
    /// Refuses what the live tool refuses: a union left in several pieces and
    /// a Subtract target nothing reaches.
    static func design(
        _ kind: BooleanKind,
        instances: [BooleanCore.Operand],
        targets: [BooleanCore.Operand],
        operation: FeatureID,
        naming: TopoNaming?,
        next nextRevision: () -> UInt64,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> Result<[BooleanCore.DesignResult], BooleanCore.Failure> {
        if kind != .intersect,
           case let .failed(message)? = touchRefusal(kind, instances: instances.map(\.body), targets: targets.map(\.body),
                                                     isCancelled: isCancelled) {
            return .failure(.failed(.kernelFailure(message)))
        }
        if kind == .union {
            let all = targets + instances
            let joined = BooleanCore.design(.union, targets: all, tools: [], resultIDs: Array(all.prefix(1).map(\.body.id)),
                                            operation: operation, naming: naming, next: nextRevision,
                                            isCancelled: isCancelled)
            if case let .success(results) = joined, let solid = results.first?.output.handle,
               !BooleanBuild.hangsTogether(solid, of: all.map(\.body)) {
                return .failure(.failed(.kernelFailure(BooleanBuild.apartMessage)))
            }
            return joined
        }
        return BooleanCore.design(kind, targets: targets, tools: instances, resultIDs: targets.map(\.body.id),
                                  operation: operation, naming: naming, next: nextRevision,
                                  isCancelled: isCancelled)
    }

    // MARK: Live

    struct Request: Sendable {
        var kind: BooleanKind
        var sources: [Body]
        var targets: [Body]
        var spec: PatternSpec
    }

    /// The live tool's build, on whatever thread calls it (under its OCCT
    /// cancel token). Cheap bounds refusals first, then `BooleanBuild.run`.
    /// The B-reps are read in place: pass copies.
    static func run(_ request: Request, isCancelled: @escaping @Sendable () -> Bool) -> BooleanBuild.Outcome {
        guard !isCancelled() else { return .cancelled }
        guard let instances = operands(sources: request.sources.map { BooleanCore.Operand(body: $0) },
                                       spec: request.spec, operation: FeatureID(), isCancelled: isCancelled)?
            .map(\.body) else { return .cancelled }
        if let refusal = touchRefusal(request.kind, instances: instances, targets: request.targets,
                                      isCancelled: isCancelled) {
            return refusal
        }
        let build = request.kind == .union
            ? BooleanBuild.Request(kind: .union, targets: request.targets + instances, tools: [],
                                   keepTargets: false, copyIDs: [])
            : BooleanBuild.Request(kind: request.kind, targets: request.targets, tools: instances,
                                   keepTargets: false, copyIDs: [])
        return BooleanBuild.run(build, isCancelled: isCancelled)
    }

    /// Why the bodies cannot combine, by their world bounds, or nil. Only
    /// what is clearly apart: bodies placed face to face go on to the kernel.
    static func touchRefusal(_ kind: BooleanKind, instances: [Body], targets: [Body],
                             isCancelled: () -> Bool = { false }) -> BooleanBuild.Outcome? {
        let instanceBoxes = instances.map(Self.bounds)
        let targetBoxes = targets.map(Self.bounds)
        switch kind {
        case .union:
            let boxes = targetBoxes + instanceBoxes
            guard !boxes.isEmpty else { return nil }
            var reached = Set([0])
            var open = [0]
            while let index = open.popLast() {
                if isCancelled() { return .cancelled }
                for next in boxes.indices where !reached.contains(next) && boxes[index].intersects(boxes[next]) {
                    reached.insert(next)
                    open.append(next)
                }
            }
            if reached.count < boxes.count {
                return .failed(BooleanBuild.apartMessage)
            }
        case .subtract:
            for (target, box) in zip(targets, targetBoxes) {
                if isCancelled() { return .cancelled }
                if !instanceBoxes.contains(where: box.intersects) {
                    return .failed(L("“\(target.name)” doesn't touch the pattern"))
                }
            }
        case .intersect:
            var touches = false
            for box in targetBoxes where instanceBoxes.contains(where: box.intersects) {
                touches = true
                break
            }
            if isCancelled() { return .cancelled }
            if !touches { return .empty }
        }
        return nil
    }

    /// World box from the render mesh's local box, grown past the rounding of
    /// its single-precision corners so that bodies face to face still meet.
    static func bounds(_ body: Body) -> Euclid.Bounds {
        let box = body.render.localAABB
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        for i in 0..<8 {
            let corner = SIMD3<Double>(Double(i & 1 == 0 ? box.min.x : box.max.x),
                                       Double(i & 2 == 0 ? box.min.y : box.max.y),
                                       Double(i & 4 == 0 ? box.min.z : box.max.z))
            let world = body.transform.applying(to: corner)
            lo = simd_min(lo, world)
            hi = simd_max(hi, world)
        }
        let pad = 1e-4 + 1e-6 * max(simd_reduce_max(simd_abs(lo)), simd_reduce_max(simd_abs(hi)))
        lo -= pad
        hi += pad
        return Euclid.Bounds(min: Vector(lo.x, lo.y, lo.z), max: Vector(hi.x, hi.y, hi.z))
    }
}
