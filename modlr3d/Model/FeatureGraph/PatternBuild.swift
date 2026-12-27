//
//  PatternBuild.swift
//  modlr3d
//
//  A pattern with a result: the originals and every copy joined where they
//  touch (Union), or cutting or intersecting the picked bodies (Subtract,
//  Intersect). A picked body may be one of the originals; only the copies then
//  act on it. The replay and the live Linear Pattern tool both build it here,
//  so they agree.
//

import Euclid
import Foundation
import simd

nonisolated enum PatternBuild {

    // MARK: Outputs

    /// A pattern step's output ids, given one id per copy (in the order
    /// `operands` makes them). New Body has the copies; Subtract and Intersect
    /// their targets. A Union can leave several bodies, each wearing the id of
    /// its first body in the order targets, originals, copies, so every one of
    /// those is listed and what a replay leaves never needs a new id. `left` is
    /// what the Union is known to have made: other targets and originals then
    /// stay off the list.
    static func outputIDs(sources: [BodyID], result: BooleanIntent?, copies: [BodyID],
                          left: Set<BodyID>? = nil) -> [BodyID] {
        guard let result = normalised(result) else { return copies }
        let targets = result.resolvedTargets.map(\.bodyID)
        guard result.op == .union else { return targets }
        let own = targets + sources.filter { !targets.contains($0) }
        return own.filter { left?.contains($0) ?? true } + copies
    }

    /// The targets and originals of a Union step, nil for any other step. What
    /// its `outputBodyIDs` lists besides these is its copies.
    static func unionInputs(_ kind: FeatureKind) -> Set<BodyID>? {
        guard case let .pattern(body, _, extras, result?) = kind, result.op == .union else { return nil }
        return Set(([body] + (extras ?? []) + result.resolvedTargets).map(\.bodyID))
    }

    /// A pattern step's output ids after an edit. A copy that is still there
    /// keeps its id (`replacing` is the old source the first new one stands in
    /// for); Subtract and Intersect record none to carry on.
    static func editedOutputs(
        oldSpec: PatternSpec, oldSources: [BodyID], oldOutputs: [BodyID], oldResult: BooleanIntent?,
        newSpec: PatternSpec, newSources: [BodyID], newResult: BooleanIntent?, replacing: BodyID? = nil
    ) -> [BodyID] {
        var sources = oldSources
        if let replacing, let first = newSources.first, let i = sources.firstIndex(of: replacing),
           !sources.contains(first) {
            sources[i] = first
        }
        let oldCopies: [BodyID]
        switch normalised(oldResult)?.op {
        case nil: oldCopies = oldOutputs
        case .union?:
            let own = outputIDs(sources: oldSources, result: oldResult, copies: [])
            oldCopies = oldOutputs.filter { !own.contains($0) }
        default: oldCopies = []
        }
        return outputIDs(sources: newSources, result: newResult, copies: PatternKit.remappedOutputIDs(
            oldSpec: oldSpec, oldSources: sources, oldOutputs: oldCopies,
            newSpec: newSpec, newSources: newSources))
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
    /// original's solid and local mesh at another placement, under the next of
    /// `copyIDs` (a fresh id past their end).
    static func operands(
        sources: [BooleanCore.Operand],
        spec: PatternSpec,
        operation: FeatureID,
        copyIDs: [BodyID] = [],
        copyTable: ((Body) -> FaceTable?)? = nil,
        isCancelled: () -> Bool = { false }
    ) -> [BooleanCore.Operand]? {
        let transforms = PatternKit.transforms(for: spec, referencePoint: worldCenter(of: sources.map(\.body)))
        let keys = PatternKit.gridKeys(for: spec)
        var out = sources
        var ids = copyIDs.makeIterator()
        for source in sources {
            let body = source.body
            let local = body.euclid ?? (body.brep == nil ? body.euclidMesh() : nil)
            for i in 1..<max(1, min(transforms.count, keys.count)) {
                if isCancelled() { return nil }
                var copy = Body(
                    id: ids.next() ?? BodyID(), name: body.name,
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

    /// What a pattern's boolean leaves.
    struct Built {
        var results: [BooleanCore.DesignResult]
        /// A Union's targets and originals that touch nothing, left as they are.
        var kept: Set<BodyID> = []
    }

    static var nothingTouchesMessage: String { L("No two bodies touch, so there is nothing to join") }

    /// `instances` without the originals picked as targets: what acts on them.
    static func cutters(_ instances: [BooleanCore.Operand], targets: [BooleanCore.Operand]) -> [BooleanCore.Operand] {
        let picked = Set(targets.map(\.body.id))
        return instances.filter { !picked.contains($0.body.id) }
    }

    /// The boolean of `instances` (`sourceCount` originals, then the copies)
    /// with `targets`. Union gives one result per group of bodies that touch,
    /// and one per copy that touches nothing. Refuses what the live tool
    /// refuses: a Union where nothing touches, and a Subtract target nothing
    /// reaches.
    static func design(
        _ kind: BooleanKind,
        instances: [BooleanCore.Operand],
        sourceCount: Int,
        targets: [BooleanCore.Operand],
        operation: FeatureID,
        naming: TopoNaming?,
        next nextRevision: () -> UInt64,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> Result<Built, BooleanCore.Failure> {
        guard kind == .union else {
            let tools = cutters(instances, targets: targets)
            if kind == .subtract,
               case let .failed(message)? = touchRefusal(kind, instances: tools.map(\.body), targets: targets.map(\.body),
                                                         isCancelled: isCancelled) {
                return .failure(.failed(.kernelFailure(message)))
            }
            return BooleanCore.design(kind, targets: targets, tools: tools, resultIDs: targets.map(\.body.id),
                                      operation: operation, naming: naming, next: nextRevision,
                                      isCancelled: isCancelled)
                .map { Built(results: $0) }
        }
        let all = targets + instances
        guard let groups = touchingGroups(all.map(\.body), isCancelled: isCancelled) else { return .failure(.cancelled) }
        guard groups.contains(where: { $0.count > 1 }) else {
            return .failure(.failed(.kernelFailure(nothingTouchesMessage)))
        }
        var built = Built(results: [])
        for group in groups {
            let members = group.map { all[$0] }
            if members.count == 1 {
                if group[0] < targets.count + sourceCount {
                    built.kept.insert(members[0].body.id)
                } else {
                    var copy = members[0]
                    copy.body.meshRevision = nextRevision()
                    built.results.append(BooleanCore.DesignResult(
                        targetIndex: group[0],
                        output: BooleanCore.Output(body: copy.body, handle: copy.body.brep, names: copy.names,
                                                   inputTables: copy.table.map { [$0] } ?? []),
                        table: copy.table))
                }
                continue
            }
            switch BooleanCore.design(.union, targets: members, tools: [], resultIDs: [members[0].body.id],
                                      operation: operation, naming: naming, next: nextRevision,
                                      isCancelled: isCancelled) {
            case let .failure(failure):
                return .failure(failure)
            case let .success(joined):
                if let solid = joined.first?.output.handle, !BooleanBuild.hangsTogether(solid, of: members.map(\.body)) {
                    return .failure(.failed(.kernelFailure(BooleanBuild.apartMessage)))
                }
                built.results += joined.map {
                    BooleanCore.DesignResult(targetIndex: group[0], output: $0.output, table: $0.table)
                }
            }
        }
        return .success(built)
    }

    // MARK: Touching

    /// `bodies` in groups that hang together by touching, by index, each group
    /// and its members in the order given. Nil when cancelled.
    static func touchingGroups(_ bodies: [Body], isCancelled: () -> Bool = { false }) -> [[Int]]? {
        let boxes = bodies.map(Self.bounds)
        var group = Array(bodies.indices)
        func root(_ i: Int) -> Int {
            var i = i
            while group[i] != i {
                group[i] = group[group[i]]
                i = group[i]
            }
            return i
        }
        var known: [Contact: Bool] = [:]
        for i in bodies.indices {
            for j in bodies.indices.dropFirst(i + 1) where boxes[i].intersects(boxes[j]) {
                let a = root(i), b = root(j)
                guard a != b else { continue }
                if isCancelled() { return nil }
                if touches(bodies[i], bodies[j], known: &known) { group[max(a, b)] = min(a, b) }
            }
        }
        // A cancelled kernel answers every question wrong.
        if isCancelled() { return nil }
        return Dictionary(grouping: bodies.indices, by: root).sorted { $0.key < $1.key }.map(\.value)
    }

    /// Two solids and where one sits seen from the other. A pattern repeats
    /// the same few of these however many copies it has.
    private struct Contact: Hashable {
        var solids: [ObjectIdentifier]
        var placement: [Int64]

        init(_ a: BRepHandle, _ from: Transform3D, _ b: BRepHandle, _ to: Transform3D) {
            let turn = from.rotation.inverse
            let shift = turn.act(to.translation - from.translation)
            let rotation = (turn * to.rotation).vector
            solids = [ObjectIdentifier(a), ObjectIdentifier(b)]
            placement = [shift.x, shift.y, shift.z, from.scale, to.scale, rotation.x, rotation.y, rotation.z, rotation.w]
                .map { Int64(($0 * 1e6).rounded()) }
        }
    }

    /// Whether joining `a` and `b`, whose boxes meet, makes fewer solids of
    /// them: they share volume or a face, not just an edge. Mesh bodies go by
    /// their boxes.
    private static func touches(_ a: Body, _ b: Body, known: inout [Contact: Bool]) -> Bool {
        guard let first = a.brep, let second = b.brep else { return true }
        let contact = Contact(first, a.transform, second, b.transform)
        if let answer = known[contact] { return answer }
        var answer = true // A join the kernel refuses is tried, and reported, in full.
        if case let .success((outcome, _))? = OCCTKernel.composedBooleanResultWithAncestry(.union, target: a, tool: b) {
            answer = OCCTKernel.solidCount(outcome.handle)
                < OCCTKernel.solidCount(first) + OCCTKernel.solidCount(second)
        }
        known[contact] = answer
        return answer
    }

    // MARK: Live

    struct Request: Sendable {
        var kind: BooleanKind
        var sources: [Body]
        var targets: [Body]
        var spec: PatternSpec
        /// The ids a Union's copies take, in `operands` order.
        var copyIDs: [BodyID] = []
    }

    enum Outcome {
        /// The bodies made, and the tool's own bodies left as they are
        /// (`Built.kept`).
        case bodies([Body], kept: Set<BodyID>, usedMesh: Bool)
        case empty
        case failed(String)
        case cancelled

        init(_ outcome: BooleanBuild.Outcome) {
            switch outcome {
            case let .bodies(bodies, usedMesh): self = .bodies(bodies, kept: [], usedMesh: usedMesh)
            case .empty: self = .empty
            case let .failed(message): self = .failed(message)
            case .cancelled: self = .cancelled
            }
        }
    }

    /// The live tool's build, on whatever thread calls it (under its OCCT
    /// cancel token). Cheap bounds refusals first, then `BooleanBuild.run`.
    /// The B-reps are read in place: pass copies.
    static func run(_ request: Request, isCancelled: @escaping @Sendable () -> Bool) -> Outcome {
        guard !isCancelled() else { return .cancelled }
        guard let instances = operands(sources: request.sources.map { BooleanCore.Operand(body: $0) },
                                       spec: request.spec, operation: FeatureID(), copyIDs: request.copyIDs,
                                       isCancelled: isCancelled) else { return .cancelled }
        guard request.kind == .union else {
            let tools = cutters(instances, targets: request.targets.map { BooleanCore.Operand(body: $0) }).map(\.body)
            if let refusal = touchRefusal(request.kind, instances: tools, targets: request.targets,
                                          isCancelled: isCancelled) {
                return Outcome(refusal)
            }
            return Outcome(BooleanBuild.run(.init(kind: request.kind, targets: request.targets, tools: tools,
                                                  keepTargets: false, copyIDs: []), isCancelled: isCancelled))
        }
        let all = request.targets + instances.map(\.body)
        guard let groups = touchingGroups(all, isCancelled: isCancelled) else { return .cancelled }
        guard groups.contains(where: { $0.count > 1 }) else { return .failed(nothingTouchesMessage) }
        var made: [Body] = [], kept: Set<BodyID> = [], anyMesh = false
        for group in groups {
            if group.count == 1 {
                if group[0] < request.targets.count + request.sources.count {
                    kept.insert(all[group[0]].id)
                } else {
                    made.append(all[group[0]])
                }
                continue
            }
            let joined = BooleanBuild.run(.init(kind: .union, targets: group.map { all[$0] }, tools: [],
                                                keepTargets: false, copyIDs: []), isCancelled: isCancelled)
            guard case let .bodies(bodies, usedMesh) = joined else { return Outcome(joined) }
            made += bodies
            anyMesh = anyMesh || usedMesh
        }
        return .bodies(made, kept: kept, usedMesh: anyMesh)
    }

    /// Why Subtract or Intersect has nothing to do, by the world bounds, or
    /// nil. Only what is clearly apart: bodies placed face to face go on to
    /// the kernel.
    static func touchRefusal(_ kind: BooleanKind, instances: [Body], targets: [Body],
                             isCancelled: () -> Bool = { false }) -> BooleanBuild.Outcome? {
        let instanceBoxes = instances.map(Self.bounds)
        let targetBoxes = targets.map(Self.bounds)
        switch kind {
        case .union:
            break
        case .subtract:
            for (target, box) in zip(targets, targetBoxes) {
                if isCancelled() { return .cancelled }
                if !instanceBoxes.contains(where: box.intersects) {
                    return .failed(L("“\(target.name)” doesn't touch the pattern"))
                }
            }
        case .intersect:
            let touches = targetBoxes.contains { instanceBoxes.contains(where: $0.intersects) }
            if isCancelled() { return .cancelled }
            if !touches { return .empty }
        }
        return nil
    }

    /// Combined world bounds centre of `bodies`, or `.zero` when empty.
    /// Shared by replay, boolean build and live circular preview so Uniform
    /// (`rotateInstances: false`) orbits about the exact same reference point.
    static func worldCenter(of bodies: [Body]) -> SIMD3<Double> {
        var lo = SIMD3<Double>(repeating: .greatestFiniteMagnitude), hi = -lo
        for body in bodies {
            let box = body.render.localAABB
            for i in 0..<8 {
                let corner = SIMD3<Double>(Double(i & 1 == 0 ? box.min.x : box.max.x),
                                           Double(i & 2 == 0 ? box.min.y : box.max.y),
                                           Double(i & 4 == 0 ? box.min.z : box.max.z))
                let world = body.transform.applying(to: corner)
                lo = simd_min(lo, world)
                hi = simd_max(hi, world)
            }
        }
        return lo.x <= hi.x ? (lo + hi) / 2 : .zero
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
