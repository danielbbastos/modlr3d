//
//  EditorViewModel+BooleanTool.swift
//  modlr3d
//
//  Union, Subtract and Intersect as a body tool: taps pick bodies into its
//  sets (`BooleanToolState`), the result previews off the main actor as soon
//  as it can be built, and Apply commits that very result. History "Edit
//  Tool" reopens the tool on a step's sets, previewing from its input bodies.
//

import Euclid
import Foundation
import simd

extension EditorMode {
    /// The boolean armed, if this is Union / Subtract / Intersect.
    var booleanToolKind: BooleanKind? {
        if case .pickingBooleanTool(let kind) = self { return kind }
        return nil
    }
}

/// A body as a preview read it: equal means the preview still holds.
struct BooleanToolInput: Equatable {
    var id: BodyID
    var name: String
    var meshRevision: UInt64
    var transform: Transform3D
    var brep: ObjectIdentifier?

    init(_ body: Body) {
        id = body.id
        name = body.name
        meshRevision = body.meshRevision
        transform = body.transform
        brep = body.brep.map(ObjectIdentifier.init)
    }
}

/// A preview that landed, for the request it was made for.
struct BooleanToolResult {
    enum Outcome {
        case bodies([Body], meshLost: Bool)
        case failed(String)
    }

    var requestID: Int
    var state: BooleanToolState
    var outcome: Outcome
    var revision: UInt64

    var bodies: [Body]? {
        if case let .bodies(bodies, _) = outcome { return bodies }
        return nil
    }

    var failure: String? {
        if case let .failed(message) = outcome { return message }
        return nil
    }

    /// An input had an exact solid and the result has lost it.
    var meshLost: Bool {
        if case let .bodies(_, lost) = outcome { return lost }
        return false
    }
}

/// The tool's words: titles, rows and hints.
nonisolated enum BooleanToolText {
    static func title(_ kind: BooleanKind) -> String {
        switch kind {
        case .union: L("Union")
        case .subtract: L("Subtract")
        case .intersect: L("Intersect")
        }
    }

    /// The rail's icon for the tool.
    static func symbol(_ kind: BooleanKind) -> String {
        switch kind {
        case .union: "plus.square.on.square"
        case .subtract: "minus.square"
        case .intersect: "square.on.square.intersection.dashed"
        }
    }

    static func instruction(_ kind: BooleanKind) -> String {
        switch kind {
        case .union: L("Pick the bodies to join")
        case .subtract: L("Pick the body to cut, then the bodies to cut away")
        case .intersect: L("Pick bodies that overlap to keep what they share")
        }
    }

    /// The options window's list for each set. Union has one.
    static func listTitle(_ kind: BooleanKind, primary: Bool) -> String {
        switch kind {
        case .union: L("Bodies")
        case .subtract: primary ? L("Cut From") : L("Cut With")
        case .intersect: primary ? L("First Set") : L("Second Set")
        }
    }

    static func keepTitle(_ kind: BooleanKind, primary: Bool) -> String {
        switch kind {
        case .union: L("Keep Originals")
        case .subtract: primary ? L("Keep Cut Bodies") : L("Keep Cutting Bodies")
        case .intersect: primary ? L("Keep First Set") : L("Keep Second Set")
        }
    }

    /// What an empty list says.
    static func emptyList(_ kind: BooleanKind, primary: Bool) -> String {
        switch kind {
        case .union: L("Tap bodies to join")
        case .subtract: primary ? L("Tap the body to cut") : L("Tap the bodies to cut away")
        case .intersect: primary ? L("Tap a body") : L("Tap the bodies it overlaps")
        }
    }

    static func nothingLeft(_ kind: BooleanKind) -> String {
        switch kind {
        case .intersect: L("The bodies don't overlap, so nothing is shared")
        default: L("Nothing would be left")
        }
    }

    static var meshWarning: String {
        L("The exact solid could not be built, so the result is a mesh. Booleans and edits on it may be less precise.")
    }
}

extension EditorViewModel {
    /// The tool's state while its mode is on.
    var armedBooleanTool: BooleanToolState? {
        mode.booleanToolKind != nil ? booleanTool : nil
    }

    /// Bodies shown now, an edited step's inputs included: the tool needs
    /// two of them.
    var visibleBodyCount: Int { booleanCandidateBodies().count }

    // MARK: - Arming and leaving

    /// Arm Union, Subtract or Intersect on what is selected, in pick order
    /// (none, one or several bodies). While a step is edited, it is the step
    /// that changes kind.
    func armBoolean(_ kind: BooleanKind) {
        guard visibleBodyCount >= 2 else { return }
        if booleanEditingFeature != nil, let state = armedBooleanTool {
            booleanTool = state.retyped(to: kind)
            mode = .pickingBooleanTool(kind)
            booleanToolStateChanged()
            return
        }
        let ordered = armedBooleanTool?.picked ?? selectionOrder
        cancelTransientPicks()
        cancelTool()
        let available = Set(booleanCandidateBodies().map(\.id))
        booleanCopyIDs = [:]
        booleanGhostIDs = [:]
        booleanTool = BooleanToolState(kind: kind, ordered: ordered.filter(available.contains))
        mode = .pickingBooleanTool(kind)
        booleanToolStateChanged()
    }

    /// Leave the tool, whatever it was doing.
    func cancelBooleanPicking() {
        if mode.booleanToolKind != nil {
            mode = .idle
        } else {
            booleanToolLeft()
        }
    }

    /// Everything the tool held goes: `mode`'s didSet calls this when the
    /// mode moves on.
    func booleanToolLeft() {
        booleanCancelToken?.isCancelled = true
        booleanCancelToken = nil
        booleanRequestID &+= 1
        booleanTool = nil
        booleanResult = nil
        booleanRequestInputs = []
        booleanApplyPending = false
        isComputingBoolean = false
        booleanEditingFeature = nil
        booleanEditInputs = nil
        booleanEditKey = nil
        booleanCopyIDs = [:]
        booleanGhostIDs = [:]
    }

    /// The Computing card's Cancel: stop waiting, keep the tool.
    func cancelBooleanComputation() {
        booleanApplyPending = false
        isComputingBoolean = false
    }

    // MARK: - Picks

    /// What the edited step, as recorded, used up, what it kept, and the
    /// bodies it made. A result that replaces its target wears the target's
    /// id, which a step the agent recorded does not list in its outputs.
    private var booleanEditedStep: (consumed: Set<BodyID>, kept: Set<BodyID>, results: Set<BodyID>)? {
        guard let id = booleanEditingFeature, let node = session.document.features.node(id),
              case let .boolean(kind, target, tools, design) = node.kind else { return nil }
        let targetIDs = Set(([target] + (design?.extraTargets ?? [])).map(\.bodyID))
        let toolIDs = Set(tools.map(\.bodyID))
        let keepTargets = design?.keepTargets ?? false
        let keepTools = kind == .union ? keepTargets : design?.keepTools ?? false
        return (consumed: (keepTargets ? [] : targetIDs).union(keepTools ? [] : toolIDs),
                kept: (keepTargets ? targetIDs : []).union(keepTools ? toolIDs : []),
                results: Set(node.outputBodyIDs).union(keepTargets ? [] : targetIDs))
    }

    /// The bodies a tap can pick: shown ones, and while a step is edited
    /// the bodies it read in their place.
    func booleanCandidateBodies() -> [Body] {
        var out: [Body] = []
        var seen = Set<BodyID>()
        let step = booleanEditedStep
        func shown(_ id: BodyID) -> Bool {
            // What the step used up comes back when it opens. Hidden or
            // isolated under such an id is the step's result, not the input.
            if step?.consumed.contains(id) == true { return true }
            let hidden = session.document.body(with: id)?.isHidden ?? false
            return !hidden && (step?.kept.contains(id) == true || (isolatedBodyIDs?.contains(id) ?? true))
        }
        if let inputs = booleanEditInputs {
            for body in inputs where shown(body.id) && seen.insert(body.id).inserted { out.append(body) }
        }
        // The step's own results stand for what it read.
        let skipped = step?.results ?? []
        for body in session.document.bodies
        where !body.isHidden && (isolatedBodyIDs?.contains(body.id) ?? true)
            && !skipped.contains(body.id) && seen.insert(body.id).inserted {
            out.append(body)
        }
        return out
    }

    /// A picked body's geometry: the edited step's input, else the document's.
    func booleanSourceBody(_ id: BodyID) -> Body? {
        booleanEditInputs?.first { $0.id == id } ?? session.document.body(with: id)
    }

    /// A tap while armed: on a body it joins or leaves a set; on nothing it
    /// applies the result showing, if there is one.
    func handleBooleanToolTap(ray: Ray) {
        guard armedBooleanTool != nil else { return }
        // Hit the bodies as they are, not the preview: a ghost is still a pick.
        let picks = booleanCandidateBodies().map {
            BodyDrawable(id: $0.id, renderMesh: $0.render, edges: nil, meshRevision: $0.meshRevision,
                         modelMatrix: $0.transform.matrixFloat, baseColor: .zero)
        }
        guard let hit = HitTester.pickBody(ray: ray, in: ViewportScene(bodies: picks)) else {
            if booleanCurrentResult?.bodies != nil { applyBodyTool() }
            return
        }
        toggleBooleanBody(hit.bodyID)
    }

    /// A tap on a body, or on its row in Items: it joins the armed tool or
    /// leaves it.
    func toggleBooleanBody(_ id: BodyID) {
        guard var state = armedBooleanTool else { return }
        if !state.contains(id) {
            if let refusal = booleanEditRefusal(id, kind: state.kind) {
                errorMessage = refusal
                return
            }
            // Items also lists bodies that are not on screen.
            guard booleanCandidateBodies().contains(where: { $0.id == id }) else {
                showNotice(L("Show this body first to pick it."))
                return
            }
        }
        state.tap(id)
        setBooleanTool(state)
    }

    /// The badge's tap: the body moves to the other set.
    func flipBooleanBody(_ id: BodyID) {
        guard var state = armedBooleanTool else { return }
        state.flip(id)
        setBooleanTool(state)
    }

    /// A chip's x in the options window.
    func removeBooleanBody(_ id: BodyID) {
        guard var state = armedBooleanTool else { return }
        state.remove(id)
        setBooleanTool(state)
    }

    func setBooleanKeep(primary: Bool, _ keep: Bool) {
        guard var state = armedBooleanTool else { return }
        if primary { state.keepPrimary = keep } else { state.keepSecondary = keep }
        setBooleanTool(state)
    }

    func setBooleanTool(_ state: BooleanToolState) {
        guard mode.booleanToolKind != nil, state != booleanTool else { return }
        booleanTool = state
        booleanToolStateChanged()
    }

    /// The picks are the selection, and the preview follows them. An Apply
    /// that was waiting was for other picks.
    private func booleanToolStateChanged() {
        guard let state = armedBooleanTool else { return }
        cancelBooleanComputation()
        let picked = Set(state.picked)
        if selection != picked { selection = picked }
        requestBooleanPreview()
    }

    /// The document changed, by any route. An edited step closes with nothing
    /// applied when anything up to it in the history changed: the bodies it
    /// shows and can pick, its own or not, are from before.
    func booleanDocumentChanged() {
        guard armedBooleanTool != nil else { return }
        if let id = booleanEditingFeature,
           session.document.features.node(id) == nil || booleanHistoryKey(upTo: id) != booleanEditKey {
            cancelBooleanPicking()
            selection.removeAll()
            return
        }
        pruneBooleanTool()
    }

    /// The history up to the step `id`, itself included. Names and visibility
    /// are left out: they change no geometry.
    private func booleanHistoryKey(upTo id: FeatureID) -> UInt64? {
        var graph = session.document.features
        guard let index = graph.index(of: id) else { return nil }
        graph.nodes = graph.nodes[...index].map { node in
            var node = node
            node.name = ""
            return node
        }
        if let rollback = graph.rollbackIndex, rollback > index { graph.rollbackIndex = nil }
        let planes = session.document.planes.map { plane in
            var plane = plane
            plane.isHidden = false
            return plane
        }
        return graph.evalInputsKey(sketches: session.document.sketches, planes: planes)
    }

    /// Without the bodies that are gone, hidden or isolated away (and
    /// `removing`, about to be deleted). Previews again when a pick went or
    /// a picked body changed.
    func pruneBooleanTool(removing: Set<BodyID> = []) {
        guard let state = armedBooleanTool else { return }
        let available = Set(booleanCandidateBodies().map(\.id)).subtracting(removing)
        let pruned = state.pruned(keeping: available)
        if pruned != state {
            booleanTool = pruned
            booleanToolStateChanged()
            return
        }
        if selection != Set(state.picked) { selection = Set(state.picked) }
        if booleanInputs(of: state) != booleanRequestInputs { requestBooleanPreview() }
    }

    private func booleanInputs(of state: BooleanToolState) -> [BooleanToolInput] {
        state.picked.compactMap(booleanSourceBody).map(BooleanToolInput.init)
    }

    /// Why `id` cannot join the edited step, or nil. Only a body a feature
    /// made before the step can be replayed into it.
    func booleanEditRefusal(_ id: BodyID, kind: BooleanKind) -> String? {
        guard let featureID = booleanEditingFeature else { return nil }
        if booleanProducer(of: id, before: featureID) != nil { return nil }
        if featureNode(owning: id) != nil {
            return L("Pick a body created before this \(LKey(kind.rawValue)) in the history.")
        }
        return L("Only a body created by a feature can be in this \(LKey(kind.rawValue)) — this one is an import or copy.")
    }

    /// The step that made `id` before `featureID` runs.
    func booleanProducer(of id: BodyID, before featureID: FeatureID) -> FeatureID? {
        let nodes = session.document.features.nodes
        guard let index = nodes.firstIndex(where: { $0.id == featureID }) else { return nil }
        return nodes[..<index].last { $0.outputBodyIDs.contains(id) }?.id
    }

    // MARK: - Preview

    /// The landed result, if it is for what the tool asks now.
    var booleanCurrentResult: BooleanToolResult? {
        guard let result = booleanResult, result.requestID == booleanRequestID,
              result.state == armedBooleanTool else { return nil }
        return result
    }

    /// A preview is on its way.
    var booleanPreviewComputing: Bool { booleanCancelToken != nil }

    var canCommitBooleanTool: Bool {
        guard let state = armedBooleanTool, state.canBuild else { return false }
        if let result = booleanCurrentResult { return result.bodies != nil }
        return booleanPreviewComputing
    }

    /// The id a kept copy of `target` gets, the same for the tool's life.
    func booleanCopyID(for target: BodyID) -> BodyID {
        if let id = booleanCopyIDs[target] { return id }
        let id = BodyID()
        booleanCopyIDs[target] = id
        return id
    }

    func booleanGhostID(for body: BodyID) -> BodyID {
        if let id = booleanGhostIDs[body] { return id }
        let id = BodyID()
        booleanGhostIDs[body] = id
        return id
    }

    /// Why the picks cannot combine at all, by their bounds, or nil.
    func booleanTouchRefusal(_ state: BooleanToolState) -> String? {
        func bounds(_ id: BodyID) -> Euclid.Bounds? { booleanSourceBody(id).map(Self.worldBounds(of:)) }
        func name(_ id: BodyID) -> String { booleanSourceBody(id)?.name ?? "" }
        switch state.kind {
        case .union:
            let boxes = state.primary.map(bounds)
            func touching(_ index: Int) -> [Int] {
                guard let own = boxes[index] else { return [] }
                return boxes.indices.filter { $0 != index && (boxes[$0].map(own.intersects) ?? false) }
            }
            if let alone = boxes.indices.first(where: { boxes[$0] != nil && touching($0).isEmpty }) {
                return L("“\(name(state.primary[alone]))” doesn't touch the other bodies")
            }
            // Each touches another, but they must all hang together.
            var reached: Set<Int> = [0]
            var open = [0]
            while let index = open.popLast() {
                for next in touching(index) where reached.insert(next).inserted { open.append(next) }
            }
            if let apart = boxes.indices.first(where: { boxes[$0] != nil && !reached.contains($0) }) {
                return L("“\(name(state.primary[0]))” and “\(name(state.primary[apart]))” aren't connected")
            }
        case .subtract:
            for id in state.secondary {
                guard let own = bounds(id) else { continue }
                if !state.primary.contains(where: { bounds($0).map(own.intersects) ?? false }) {
                    return L("“\(name(id))” doesn't touch the bodies to cut")
                }
            }
        case .intersect:
            let touches = state.primary.contains { p in
                guard let a = bounds(p) else { return false }
                return state.secondary.contains { bounds($0).map(a.intersects) ?? false }
            }
            if !touches { return BooleanToolText.nothingLeft(.intersect) }
        }
        return nil
    }

    /// Build the result for the current picks off the main actor. A newer
    /// request cancels this one, and a result for an older one never shows.
    func requestBooleanPreview() {
        booleanCancelToken?.isCancelled = true
        booleanCancelToken = nil
        booleanRequestID &+= 1
        booleanResult = nil
        booleanRequestInputs = armedBooleanTool.map(booleanInputs(of:)) ?? []
        guard let state = armedBooleanTool, state.canBuild else { return }
        let requestID = booleanRequestID
        if let refusal = booleanTouchRefusal(state) {
            booleanResult = BooleanToolResult(requestID: requestID, state: state,
                                              outcome: .failed(refusal), revision: 0)
            finishPendingBooleanApply()
            return
        }
        // `BooleanBuild` takes Union's bodies all as targets.
        let targetBodies = state.primary.compactMap(booleanSourceBody)
        let toolBodies = state.secondary.compactMap(booleanSourceBody)
        guard targetBodies.count == state.primary.count, toolBodies.count == state.secondary.count else {
            cancelBooleanComputation()
            return
        }
        let request = BooleanBuild.Request(
            kind: state.kind, targets: targetBodies, tools: toolBodies,
            keepTargets: state.keepTargets, copyIDs: state.targets.map(booleanCopyID(for:)))
        let hadBRep = (targetBodies + toolBodies).contains { $0.brep != nil }
        let token = CancelToken()
        booleanCancelToken = token
        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                Self.runBooleanPreview(request, token: token)
            }.value
            self?.finishBooleanPreview(outcome, state: state, requestID: requestID,
                                       hadBRep: hadBRep, token: token)
        }
    }

    /// The build itself, on deep copies taken under the kernel gate (the
    /// document may touch the originals meanwhile), under the token.
    nonisolated static func runBooleanPreview(_ request: BooleanBuild.Request,
                                              token: CancelToken) -> BooleanBuild.Outcome {
        guard !token.isCancelled else { return .cancelled }
        let copied: BooleanBuild.Request? = PreviewKernelGate.run {
            func copy(_ body: Body) -> Body? {
                guard let brep = body.brep else { return body }
                guard let handle = OCCTKernel.deepCopy(brep) else { return nil }
                var copy = body
                copy.brep = handle
                return copy
            }
            var copied = request
            copied.targets = request.targets.compactMap(copy)
            copied.tools = request.tools.compactMap(copy)
            guard copied.targets.count == request.targets.count,
                  copied.tools.count == request.tools.count else { return nil }
            return copied
        }
        guard let copied else {
            return .failed(L("The \(LKey(request.kind.rawValue)) could not copy the solids."))
        }
        #if DEBUG
        if BooleanRunDebug.buildDelay > 0 { Thread.sleep(forTimeInterval: BooleanRunDebug.buildDelay) }
        if (copied.targets + copied.tools).allSatisfy({ $0.brep != nil }) {
            BooleanRunDebug.recordOCCT()
        } else {
            BooleanRunDebug.recordEuclidFallback()
        }
        #endif
        guard !token.isCancelled else { return .cancelled }
        return OCCTKernel.withCancelToken(token.occtToken) {
            BooleanBuild.run(copied, isCancelled: { token.isCancelled })
        }
    }

    func finishBooleanPreview(_ outcome: BooleanBuild.Outcome, state: BooleanToolState, requestID: Int,
                              hadBRep: Bool, token: CancelToken) {
        if booleanCancelToken === token { booleanCancelToken = nil }
        guard !token.isCancelled, requestID == booleanRequestID, armedBooleanTool == state else { return }
        let result: BooleanToolResult.Outcome
        switch outcome {
        case .cancelled:
            return
        case .empty:
            result = .failed(BooleanToolText.nothingLeft(state.kind))
        case let .failed(message):
            result = .failed(message)
        case let .bodies(bodies, usedMesh):
            result = .bodies(bodies, meshLost: usedMesh && hadBRep)
        }
        booleanPreviewRevision &+= 1
        booleanResult = BooleanToolResult(requestID: requestID, state: state,
                                          outcome: result, revision: booleanPreviewRevision)
        finishPendingBooleanApply()
    }

    /// Apply was waiting for this result.
    private func finishPendingBooleanApply() {
        guard booleanApplyPending else { return }
        booleanApplyPending = false
        isComputingBoolean = false
        if booleanCurrentResult?.bodies != nil { commitBooleanTool() }
    }

    // MARK: - Status

    /// The pill's status: why it cannot be built, in plain words.
    var booleanToolStatus: BodyToolText.Status? {
        guard armedBooleanTool != nil, let failure = booleanCurrentResult?.failure else { return nil }
        return BodyToolText.Status(text: failure, isFailure: true)
    }

    /// The rail's caption under Cancel selection: the bodies picked.
    var booleanToolCountText: String? {
        guard let state = armedBooleanTool else { return nil }
        return SelectionCountText.text(edges: 0, faces: 0, bodies: state.picked.count)
    }

    // MARK: - Apply

    /// The pill's Apply: the previewed result, or the running one once it lands.
    func commitBooleanTool() {
        guard let state = armedBooleanTool, state.canBuild else { return }
        guard let result = booleanCurrentResult else {
            if booleanPreviewComputing {
                booleanApplyPending = true
                isComputingBoolean = true
            }
            return
        }
        guard let bodies = result.bodies else { return }
        if booleanEditingFeature != nil {
            commitBooleanEdit(state)
            return
        }
        let document = session.document
        let targetBodies = state.targets.compactMap { document.body(with: $0) }
        let toolBodies = state.tools.compactMap { document.body(with: $0) }
        guard targetBodies.count == state.targets.count, toolBodies.count == state.tools.count else { return }
        var results: [BodyID: Body] = [:]
        for target in state.targets {
            let id = state.keepTargets ? booleanCopyID(for: target) : target
            if let body = bodies.first(where: { $0.id == id }) { results[target] = body }
        }
        let title = BooleanToolText.title(state.kind)
        let combine = CombineBodiesCommand(
            title: title, targetsBefore: targetBodies, toolsBefore: toolBodies, results: results,
            keepTargets: state.keepTargets, keepTools: state.keepTools, orderBefore: document.bodies.map(\.id))
        // A step the history can replay, when every body came from a feature.
        let step = Self.booleanStep(state, producer: { id in self.featureNode(owning: id)?.id },
                                    copyID: { self.booleanCopyID(for: $0) })
        // Closed first: the armed tool follows the document, and this changes it.
        mode = .idle
        if let step {
            let node = FeatureNode(name: state.kind.rawValue.capitalized, kind: step.kind,
                                   outputBodyIDs: step.outputs)
            session.perform(CompositeCommand(title: title, commands: [combine, AppendFeatureCommand(node: node)]))
        } else {
            session.perform(combine)
        }
        let meshLost = result.meshLost
        let produced = state.targets.compactMap { results[$0]?.id }.filter { session.document.body(with: $0) != nil }
        selection = Set(produced)
        mode = produced.first.map { .selected($0) } ?? .idle
        if meshLost { showNotice(BooleanToolText.meshWarning) }
        session.scheduleSave()
    }

    /// The `.boolean` step for `state` and its output ids, or nil when a
    /// body has no producer. Design is nil for one consumed target that an
    /// old document could have written the same way.
    static func booleanStep(_ state: BooleanToolState, producer: (BodyID) -> FeatureID?,
                            copyID: (BodyID) -> BodyID) -> (kind: FeatureKind, outputs: [BodyID])? {
        var targetRefs: [BodyRef] = []
        for id in state.targets {
            guard let owner = producer(id) else { return nil }
            targetRefs.append(BodyRef(producer: owner, bodyID: id))
        }
        var toolRefs: [BodyRef] = []
        for id in state.tools {
            guard let owner = producer(id) else { return nil }
            toolRefs.append(BodyRef(producer: owner, bodyID: id))
        }
        guard let first = targetRefs.first else { return nil }
        let needsDesign = targetRefs.count > 1 || state.keepTargets || state.keepTools
            || (state.kind == .intersect && toolRefs.count > 1)
        let design = needsDesign
            ? BooleanDesign(extraTargets: Array(targetRefs.dropFirst()),
                            keepTargets: state.keepTargets, keepTools: state.keepTools)
            : nil
        let outputs = state.keepTargets ? state.targets.map(copyID) : state.targets
        return (.boolean(kind: state.kind, target: first, tools: toolRefs, design: design), outputs)
    }

    /// Apply on an edited step: rewrite it and let the rebuild replay it.
    private func commitBooleanEdit(_ state: BooleanToolState) {
        guard let featureID = booleanEditingFeature,
              let node = session.document.features.node(featureID),
              case .boolean = node.kind,
              let step = Self.booleanStep(state, producer: { self.booleanProducer(of: $0, before: featureID) },
                                          copyID: { self.booleanCopyID(for: $0) })
        else { return }
        mode = .idle
        prepareForHistoryChange()
        let modeAtCall = mode
        let finish: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.session.save()
            guard self.mode == modeAtCall else { return }
            let live = step.outputs.filter { self.session.document.body(with: $0) != nil }
            if let first = live.first {
                self.selection = Set(live)
                self.mode = .selected(first)
            }
        }
        session.editFeature(featureID, to: step.kind, outputs: step.outputs, then: finish)
    }

    // MARK: - History "Edit Tool"

    /// Reopen the tool on a boolean step's sets and toggles, previewing from
    /// the bodies it read. False when the node is not a boolean or its
    /// target is gone.
    @discardableResult
    func beginBooleanEdit(_ id: FeatureID) -> Bool {
        guard let node = session.document.features.node(id),
              case let .boolean(kind, target, tools, design) = node.kind
        else { return false }
        guard let before = session.stateBefore(id), before.bodies[target.bodyID] != nil else {
            errorMessage = L("The target body of this \(LKey(kind.rawValue)) is gone — re-pick is not possible.")
            return false
        }
        cancelTransientPicks()
        cancelTool()
        let targets = ([target] + (design?.extraTargets ?? [])).map(\.bodyID)
        let toolIDs = tools.map(\.bodyID)
        let keepTargets = design?.keepTargets ?? false
        var state = kind == .union
            ? BooleanToolState(kind: kind, primary: targets + toolIDs)
            : BooleanToolState(kind: kind, primary: targets, secondary: toolIDs)
        state.keepPrimary = keepTargets
        state.keepSecondary = kind == .union ? keepTargets : (design?.keepTools ?? false)
        booleanEditingFeature = id
        booleanEditInputs = session.document.named(before.order.compactMap { before.bodies[$0] })
        booleanEditKey = booleanHistoryKey(upTo: id)
        booleanGhostIDs = [:]
        booleanCopyIDs = [:]
        // Kept copies keep their ids, so an edit that keeps them changes no outputs.
        if keepTargets {
            for (target, output) in zip(state.targets, node.outputBodyIDs) { booleanCopyIDs[target] = output }
        }
        booleanTool = state.pruned(keeping: Set(booleanCandidateBodies().map(\.id)))
        mode = .pickingBooleanTool(kind)
        booleanToolStateChanged()
        return true
    }

    /// The history Type choice on a boolean step: the same bodies under the
    /// other kind, with a design that kind can replay.
    nonisolated static func retypedBooleanStep(
        _ kind: FeatureKind, to picked: BooleanKind, outputs: [BodyID]
    ) -> (kind: FeatureKind, outputs: [BodyID])? {
        guard case let .boolean(current, target, tools, design) = kind else { return nil }
        var next = design
        // Union's tools follow its targets' keep.
        if current == .union, var d = next { d.keepTools = d.keepTargets; next = d }
        let extras = next?.extraTargets ?? []
        let keepTargets = next?.keepTargets ?? false
        let needsDesign = !extras.isEmpty || keepTargets || (next?.keepTools ?? false)
            || (picked == .intersect && tools.count > 1)
        next = needsDesign ? (next ?? BooleanDesign()) : nil
        let targets = [target.bodyID] + extras.map(\.bodyID)
        let slots = picked == .union ? 1 : targets.count
        var newOutputs: [BodyID]
        if keepTargets {
            newOutputs = Array(outputs.prefix(slots))
            while newOutputs.count < slots { newOutputs.append(BodyID()) }
        } else {
            newOutputs = Array(targets.prefix(slots))
        }
        return (.boolean(kind: picked, target: target, tools: tools, design: next), newOutputs)
    }

    // MARK: - Drawing

    /// Bodies the tool draws itself (and the main pass leaves out).
    var booleanHiddenBodyIDs: Set<BodyID> {
        guard let state = armedBooleanTool else { return [] }
        return Set(state.picked).union(booleanEditedStep?.results ?? [])
    }

    static let booleanPrimaryTint = SIMD4<Float>(0.35, 0.34, 0.84, 1)
    static let booleanSecondaryTint = SIMD4<Float>(0.19, 0.65, 0.68, 1)

    /// The result solid with its edges, the originals as tinted ghosts (or
    /// as bodies when kept), and the inputs of an edited step.
    func appendBooleanToolDrawables(to scene: inout ViewportScene) {
        guard let state = armedBooleanTool else { return }
        let grey = SIMD4<Float>(0.72, 0.74, 0.78, 1)
        func material(_ body: Body?) -> BodyMaterial? {
            body?.material.map { BodyMaterial(spec: $0, meshHasTexcoords: body?.render.texcoords != nil) }
        }
        func normal(_ body: Body, selected: Bool) -> BodyDrawable {
            BodyDrawable(id: body.id, renderMesh: body.render, edges: body.edges,
                         meshRevision: body.meshRevision, modelMatrix: body.transform.matrixFloat,
                         baseColor: grey,
                         selectionState: selected ? SelectionStateSelected.rawValue : SelectionStateNone.rawValue,
                         material: material(session.document.body(with: body.id) ?? body))
        }
        func ghost(_ body: Body, primary: Bool) -> BodyDrawable {
            var drawable = BodyDrawable(id: booleanGhostID(for: body.id), renderMesh: body.render,
                                        edges: body.edges, meshRevision: body.meshRevision,
                                        modelMatrix: body.transform.matrixFloat, baseColor: grey,
                                        isTranslucent: true, isGhost: true)
            drawable.ghostTint = primary ? Self.booleanPrimaryTint : Self.booleanSecondaryTint
            drawable.showsHiddenEdges = true
            return drawable
        }

        // An edited step's inputs that are not picked show as plain bodies.
        if let inputs = booleanEditInputs {
            let shown = Set(scene.bodies.map(\.id))
            let candidates = Set(booleanCandidateBodies().map(\.id))
            for body in inputs where !state.contains(body.id) && !shown.contains(body.id)
                && candidates.contains(body.id) {
                scene.bodies.append(normal(body, selected: false))
            }
        }

        let picked = state.picked.compactMap { id in booleanSourceBody(id).map { (id, $0) } }
        guard let result = booleanCurrentResult, let bodies = result.bodies else {
            // Computing, or it cannot be built: the picks as they are.
            for (id, body) in picked {
                scene.bodies.append(state.kind == .union
                                    ? normal(body, selected: true) : ghost(body, primary: state.isPrimary(id)))
            }
            return
        }
        for (index, body) in bodies.enumerated() {
            // A target left with nothing has no result, so match by id.
            let source = state.primary.first { state.keepPrimary ? booleanCopyIDs[$0] == body.id : $0 == body.id }
                .flatMap(booleanSourceBody)
            scene.bodies.append(BodyDrawable(
                id: body.id, renderMesh: body.render, edges: body.edges,
                meshRevision: (1 << 53) | (result.revision << 8) | UInt64(index & 0xFF),
                modelMatrix: body.transform.matrixFloat, baseColor: grey,
                selectionState: SelectionStateNone.rawValue, material: material(source)))
        }
        guard state.kind != .union else { return }
        for (id, body) in picked {
            let primary = state.isPrimary(id)
            let kept = primary ? state.keepPrimary : state.keepSecondary
            if kept {
                scene.bodies.append(normal(body, selected: false))
            } else {
                scene.bodies.append(ghost(body, primary: primary))
            }
        }
    }

    /// Each picked body's badge: its bounds centre on screen, set, and id.
    struct BooleanBadge: Identifiable {
        var id: BodyID
        var center: CGPoint
        var primary: Bool
        var name: String
    }

    /// The badges for Subtract and Intersect, laid out not to overlap.
    func booleanBadges() -> [BooleanBadge] {
        guard let state = armedBooleanTool, state.kind != .union, let camera = cameraControl else { return [] }
        var items: [(BodyID, CGPoint, Bool, String)] = []
        for id in state.picked {
            guard let body = booleanSourceBody(id),
                  case let center = Self.worldBounds(of: body).center,
                  let point = camera.worldToScreenPoint(SIMD3(center.x, center.y, center.z)) else { continue }
            items.append((id, point, state.isPrimary(id), body.name))
        }
        let placed = BooleanBadgeLayout.layout(items.map(\.1))
        return zip(items, placed).map { BooleanBadge(id: $0.0, center: $1, primary: $0.2, name: $0.3) }
    }

    /// The names in a set, for the options window's chips.
    func booleanBodyNames(_ ids: [BodyID]) -> [String] {
        ids.map { booleanSourceBody($0)?.name ?? L("Body") }
    }
}
