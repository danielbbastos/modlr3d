//
//  TranslateToolState.swift
//  modlr3d
//
//  Pure-value state for the interactive Translate tool: targets (bodies or a
//  construction plane), start and end points, copy toggle, active slot, and
//  status/instruction text. Testable without an editor.
//

import Foundation
import simd

nonisolated struct TranslateToolState: Equatable, Sendable {
    enum Slot: Equatable, Sendable {
        case bodies
        case start
        case end
    }

    struct BodySplit: Equatable, Sendable {
        var parametric: [BodyID]
        var direct: [BodyID]
    }

    static let equalPointTolerance: Double = 1e-9

    /// Bodies to translate, in pick order (deduplicated).
    var bodies: [BodyID] = []
    /// Construction plane to translate (when translating a plane instead of bodies).
    var planeID: ConstructionPlaneID?
    /// Body whose selected flat face is being translated (mutually exclusive with bodies/planeID).
    var faceBodyID: BodyID?
    /// Commit failure message displayed in the top pill.
    var failureMessage: String?
    /// Start point of the translation vector.
    var start: SIMD3<Double>?
    /// End point of the translation vector.
    var end: SIMD3<Double>?
    /// When true, originals stay alongside the translated copies.
    var copy: Bool = false
    /// Active pick slot in the viewport.
    var active: Slot? = .start

    init(
        bodies: [BodyID] = [],
        planeID: ConstructionPlaneID? = nil,
        faceBodyID: BodyID? = nil,
        start: SIMD3<Double>? = nil,
        end: SIMD3<Double>? = nil,
        copy: Bool = false,
        active: Slot? = nil,
        failureMessage: String? = nil
    ) {
        if faceBodyID != nil {
            self.bodies = []
            self.copy = false
        } else {
            var seen = Set<BodyID>()
            self.bodies = bodies.filter { seen.insert($0).inserted }
            self.copy = copy
        }
        self.planeID = planeID
        self.faceBodyID = faceBodyID
        self.start = start
        self.end = end
        self.failureMessage = failureMessage
        if let active {
            self.active = active
        } else {
            self.active = (self.bodies.isEmpty && planeID == nil && faceBodyID == nil) ? .bodies : .start
        }
    }

    var isFaceTarget: Bool {
        faceBodyID != nil
    }

    var canCopy: Bool {
        !isFaceTarget
    }

    var showsFaceArrows: Bool {
        isFaceTarget && start == nil
    }

    var delta: SIMD3<Double>? {
        guard let start, let end else { return nil }
        return end - start
    }

    var isSamePoint: Bool {
        delta.map { simd_length($0) <= Self.equalPointTolerance } ?? false
    }

    var hasTargets: Bool {
        !bodies.isEmpty || planeID != nil || faceBodyID != nil
    }

    var hasPreview: Bool {
        hasTargets && delta != nil && !isSamePoint
    }

    var canApply: Bool {
        hasPreview
    }

    mutating func toggleBody(_ id: BodyID) {
        guard planeID == nil, faceBodyID == nil else { return }
        if let index = bodies.firstIndex(of: id) {
            bodies.remove(at: index)
        } else {
            bodies.append(id)
        }
        if bodies.isEmpty {
            active = .bodies
        }
    }

    mutating func removeBody(_ id: BodyID) {
        guard faceBodyID == nil else { return }
        bodies.removeAll { $0 == id }
        if bodies.isEmpty && planeID == nil && faceBodyID == nil {
            active = .bodies
        }
    }

    mutating func activate(_ slot: Slot) {
        if slot == .bodies && (planeID != nil || faceBodyID != nil) { return }
        active = slot
    }

    mutating func setCopy(_ enabled: Bool) {
        guard canCopy else {
            copy = false
            return
        }
        copy = enabled
    }

    mutating func toggleCopy() {
        guard canCopy else {
            copy = false
            return
        }
        copy.toggle()
    }

    mutating func setPoint(_ point: SIMD3<Double>) {
        failureMessage = nil
        switch active {
        case .start:
            start = point
            active = (end == nil ? .end : nil)
        case .end:
            end = point
            active = nil
        case .bodies, .none:
            break
        }
    }

    mutating func clearPoint(_ slot: Slot) {
        failureMessage = nil
        switch slot {
        case .start:
            start = nil
            active = .start
        case .end:
            end = nil
            active = .end
        case .bodies:
            break
        }
    }

    mutating func tapPickedPoint(_ slot: Slot) {
        clearPoint(slot)
    }

    func pruned(keeping available: Set<BodyID>) -> TranslateToolState {
        var copy = self
        if let faceBodyID, !available.contains(faceBodyID) {
            copy.faceBodyID = nil
        }
        copy.bodies = bodies.filter(available.contains)
        if copy.bodies.isEmpty && copy.planeID == nil && copy.faceBodyID == nil {
            copy.active = .bodies
        }
        return copy
    }

    static func splitBodies(_ ids: [BodyID], hasProducer: (BodyID) -> Bool) -> BodySplit {
        var parametric: [BodyID] = []
        var direct: [BodyID] = []
        for id in ids {
            if hasProducer(id) {
                parametric.append(id)
            } else {
                direct.append(id)
            }
        }
        return BodySplit(parametric: parametric, direct: direct)
    }

    static func reconciledOutputBodyIDs(
        recordedBodies: [BodyID],
        recordedOutputs: [BodyID],
        recordedCopy: Bool,
        newBodies: [BodyID],
        newCopy: Bool,
        mint: () -> BodyID = { BodyID() }
    ) -> [BodyID] {
        if !newCopy {
            if recordedCopy {
                return [mint()]
            }
            return recordedOutputs.isEmpty ? [mint()] : recordedOutputs
        }
        if recordedCopy {
            var byBody: [BodyID: BodyID] = [:]
            for (bodyID, outputID) in zip(recordedBodies, recordedOutputs) {
                byBody[bodyID] = outputID
            }
            return newBodies.map { byBody[$0] ?? mint() }
        }
        return newBodies.map { _ in mint() }
    }
}

nonisolated enum TranslateToolText {
    static var title: String { L("Translate") }

    static func status(state: TranslateToolState) -> BodyToolText.Status? {
        if let failure = state.failureMessage, !failure.isEmpty {
            return BodyToolText.Status(text: failure, isFailure: true)
        }
        if state.isSamePoint {
            return BodyToolText.Status(
                text: L("Start and end are the same point"),
                isFailure: true
            )
        }
        if !state.bodies.isEmpty {
            let count = state.bodies.count
            return BodyToolText.Status(
                text: LCount(count, one: "\(count) body", other: "\(count) bodies"),
                isFailure: false
            )
        }
        if state.planeID != nil {
            return BodyToolText.Status(text: L("1 plane"), isFailure: false)
        }
        if state.faceBodyID != nil {
            return BodyToolText.Status(text: L("1 face"), isFailure: false)
        }
        return nil
    }

    static func instruction(state: TranslateToolState) -> String {
        if !state.hasTargets {
            return L("Select bodies to move")
        }
        if state.showsFaceArrows {
            return L("Drag an arrow or tap a start point")
        }
        if state.start == nil {
            return L("Tap a start point")
        }
        if state.end == nil {
            return L("Tap an end point")
        }
        if state.isSamePoint {
            return L("Tap a point to change it")
        }
        return L("Tap a point to change it, or Apply")
    }
}
