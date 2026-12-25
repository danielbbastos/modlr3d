//
//  DesignDocument.swift
//  modlr3d
//
//  In-memory document: plain value type mirrored to SwiftData by
//  DocumentSession. Sketches join in the sketch build step.
//

import Foundation

nonisolated struct DesignDocument: Sendable {
    var bodies: [Body] = []
    var sketches: [Sketch] = []
    var planes: [ConstructionPlane] = []
    /// Construction axes (spec §6.2). Reference geometry only — they feed
    /// Revolve, circular patterns and rotates, and never produce a body.
    var axes: [ConstructionAxis] = []
    var images: [InsertedImage] = []
    var symbols: [Symbol] = []

    /// Items Manager folders (spec §11). Membership lives here, on the
    /// folders — see `ItemFolders.swift`. Empty for documents that never
    /// made one; stored as one JSON column (`Project.itemFoldersData`).
    var itemFolders: [ItemFolder] = []

    /// Phase D (Task C1) parametric feature history. Lives on the document so
    /// undoable commands mutate it via `inout document` like every other piece
    /// of model state. Empty for pre-Phase-D projects (they render from their
    /// baked `PersistedBody` meshes until the first parametric edit). Not
    /// serialized whole — `DocumentSession.save` diffs it into `PersistedFeature`
    /// rows, mirroring the `PersistedBody` path.
    var features = FeatureGraph(nodes: [])

    /// Phase D (Task A2) parametric variables. Ordered by creation; each resolves
    /// against earlier variables only (`VariableTable.resolve`). Empty for
    /// pre-Phase-D projects. Serialized per-row into `PersistedVariable` by
    /// `DocumentSession.save` (wired in task B1), mirroring the feature path.
    var variables: [Variable] = []
    /// Measurements pinned to always show (spec §16.3).
    var pinnedMeasurements: [PinnedMeasurement] = []
    /// Drawings kept in the project (spec §15), in creation order.
    var drawings: [SavedDrawing] = []
    /// The Visualization workspace's environment (spec §14).
    var visualization = VisualizationEnvironment()
    /// Images put on bodies' surfaces (spec §14), each naming its body.
    var decals: [Decal] = []

    /// What bodies no longer here were called (`newBodyName`). Not saved.
    var removedBodyNames: [BodyID: String] = [:]

    /// Monotonic revision source for mesh changes (GPU cache invalidation).
    private var revisionCounter: UInt64 = 0

    mutating func nextRevision() -> UInt64 {
        revisionCounter += 1
        return revisionCounter
    }

    /// Every scene item a folder may hold, as it exists right now.
    var itemKeys: Set<DocumentItemKey> {
        var keys = Set<DocumentItemKey>()
        for body in bodies { keys.insert(.body(body.id)) }
        for sketch in sketches { keys.insert(.sketch(sketch.id)) }
        for plane in planes { keys.insert(.plane(plane.id)) }
        for axis in axes { keys.insert(.axis(axis.id)) }
        for image in images { keys.insert(.image(image.id)) }
        return keys
    }

    func body(with id: BodyID) -> Body? {
        bodies.first { $0.id == id }
    }

    func bodyIndex(of id: BodyID) -> Int? {
        bodies.firstIndex { $0.id == id }
    }

    /// A name for a body that comes with one of its own (a copy, an imported
    /// part): `base` itself while it is free, else the next free number —
    /// "Box" gives "Box 2", and a name that ends in a number counts on from
    /// it, so a copy of "Body 1" is "Body 2", not "Body 1 2".
    func uniqueBodyName(base: String) -> String {
        let existing = Set(bodies.map(\.name))
        if !existing.contains(base) { return base }
        var stem = base
        var n = 2
        if let space = base.lastIndex(of: " "), space != base.startIndex,
           let number = Int(base[base.index(after: space)...]), number >= 0, number < Int.max / 2 {
            stem = String(base[..<space])
            n = number + 1
        }
        while existing.contains("\(stem) \(n)") { n += 1 }
        return "\(stem) \(n)"
    }

    /// The name of a body a tool makes: "Body 1", "Body 2", …, whatever the
    /// tool. One the history makes again (Built to here moved back and on, a
    /// step skipped and unskipped) gets back the name it had, so a number a
    /// removed body had is not given to another.
    func newBodyName(for id: BodyID, taken: Set<String>) -> String {
        if let had = removedBodyNames[id], !taken.contains(had) { return had }
        return Self.numbered(L("Body"), taken: taken.union(removedBodyNames.values))
    }

    /// Bodies from a replay, which names each after its step: the ones here
    /// get the name they have here, the ones a later step used up the name
    /// they had.
    func named(_ replayed: [Body]) -> [Body] {
        var taken = Set(bodies.map(\.name))
        return replayed.map { body in
            var body = body
            body.name = self.body(with: body.id)?.name ?? newBodyName(for: body.id, taken: taken)
            taken.insert(body.name)
            return body
        }
    }

    /// An item is named after what it is and numbered from 1 ("Sketch 1",
    /// "Body 2"), the first number that is free.
    private static func numbered(_ base: String, taken: Set<String>) -> String {
        var n = 1
        while taken.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    func uniqueSketchName(base: String = L("Sketch")) -> String {
        Self.numbered(base, taken: Set(sketches.map(\.name)))
    }

    func uniqueAxisName(base: String = L("Axis")) -> String {
        Self.numbered(base, taken: Set(axes.map(\.name)))
    }

    func imageIndex(of id: InsertedImageID) -> Int? {
        images.firstIndex { $0.id == id }
    }

    func uniqueImageName(base: String = L("Image")) -> String {
        Self.numbered(base, taken: Set(images.map(\.name)))
    }

    func uniqueSymbolName(base: String = L("Symbol")) -> String {
        Self.numbered(base, taken: Set(symbols.map(\.name)))
    }
}
