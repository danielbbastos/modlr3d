import XCTest
import SwiftData
import Euclid
import simd
@testable import modlr3d

#if DEBUG
@MainActor
final class DocumentSessionSaveTests: XCTestCase {

    private func makeContext() throws -> (ModelContext, Project) {
        let schema = Schema([
            Project.self,
            ProjectFolder.self,
            PersistedBody.self,
            PersistedSketch.self,
            PersistedPlane.self,
            PersistedAxis.self,
            PersistedImage.self,
            PersistedSymbol.self,
            PersistedFeature.self,
            PersistedVariable.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Save Test")
        context.insert(project)
        return (context, project)
    }

    func testScheduleSaveEncodesOffMainAndRoundTripsBodiesSketchesFeatures() async throws {
        let (context, project) = try makeContext()
        let session = DocumentSession(project: project, modelContext: context)

        let rectID = UUID()
        let sketch = Sketch(name: "Base", plane: .ground, entities: [
            .rect(id: rectID, min: SIMD2(-5, -5), max: SIMD2(5, 5)),
        ])
        session.perform(AddSketchCommand(sketch: sketch))

        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10), placement: .identity))
        var body = Body(name: "Box", euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body.adoptBRep(brep))
        let feature = FeatureNode(
            name: "Box",
            kind: .primitive(spec: .box(width: 10, depth: 10, height: 10), placement: .identity),
            outputBodyIDs: [body.id]
        )
        session.perform(AddBodyCommand(body: body))
        session.perform(AppendFeatureCommand(node: feature, title: "Box"))

        session.scheduleSave(delay: .milliseconds(10))
        await session.debugFlushScheduledSave()

        XCTAssertEqual(session.debugLastSaveEncodedOffMain, true)
        XCTAssertNil(session.lastSaveError)

        let reloaded = DocumentSession(project: project, modelContext: context)
        XCTAssertEqual(reloaded.document.bodies.count, 1)
        XCTAssertEqual(reloaded.document.bodies.first?.id, body.id)
        XCTAssertNotNil(reloaded.document.bodies.first?.brep)
        XCTAssertEqual(reloaded.document.sketches.count, 1)
        XCTAssertEqual(reloaded.document.sketches.first?.id, sketch.id)
        XCTAssertEqual(reloaded.document.features.nodes.count, 1)
        XCTAssertEqual(reloaded.document.features.nodes.first?.id, feature.id)
    }

    /// Rolled back, closed and opened again, returned to the latest: a body
    /// the user named comes back under that name, also one named meanwhile.
    func testARolledBackBodyKeepsItsNameAcrossAReload() async throws {
        let (context, project) = try makeContext()
        let session = DocumentSession(project: project, modelContext: context)
        let ids = [BodyID(), BodyID(), BodyID()]
        for id in ids {
            session.recordAndRebuild([FeatureNode(
                name: "Box", kind: .primitive(spec: .box(width: 1, depth: 1, height: 1), placement: .identity),
                outputBodyIDs: [id])], title: "Box", mode: .inline)
        }
        XCTAssertEqual(session.document.bodies.map(\.name), ["Body 1", "Body 2", "Body 3"])
        session.perform(RenameItemCommand(item: .body(ids[1]), before: "Body 2", after: "Bracket"))
        session.setRollback(1, mode: .inline)
        XCTAssertEqual(session.document.bodies.map(\.name), ["Body 1"])
        session.perform(RenameItemCommand(item: .body(ids[2]), before: "Body 3", after: "Lid"))
        session.save()
        XCTAssertNil(session.lastSaveError)

        let reloaded = DocumentSession(project: project, modelContext: context)
        XCTAssertEqual(reloaded.document.bodies.map(\.name), ["Body 1"])
        reloaded.setRollback(nil, mode: .inline)
        XCTAssertEqual(ids.map { reloaded.document.body(with: $0)?.name }, ["Body 1", "Bracket", "Lid"])

        session.setRollback(nil, mode: .inline)
        session.save()
        XCTAssertNil(project.removedBodyNamesData, "all are back: nothing to remember")
    }

    func testRapidSecondScheduleSaveSupersedesFirstAndPersistsLatest() async throws {
        let (context, project) = try makeContext()
        let session = DocumentSession(project: project, modelContext: context)

        let brep1 = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10), placement: .identity))
        var body1 = Body(name: "First", euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body1.adoptBRep(brep1))
        session.perform(AddBodyCommand(body: body1))
        session.scheduleSave(delay: .milliseconds(80))

        let brep2 = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 20, depth: 20, height: 20), placement: .identity))
        var body2 = Body(name: "Second", euclidMesh: Euclid.Mesh([]), revision: 2)
        XCTAssertTrue(body2.adoptBRep(brep2))
        session.perform(AddBodyCommand(body: body2))
        session.scheduleSave(delay: .milliseconds(10))

        await session.debugFlushScheduledSave()
        XCTAssertEqual(session.debugLastSaveEncodedOffMain, true)
        XCTAssertNil(session.lastSaveError)

        let reloaded = DocumentSession(project: project, modelContext: context)
        XCTAssertEqual(Set(reloaded.document.bodies.map(\.name)), Set(["First", "Second"]))
    }

    func testDeleteSaveUndoSaveRestoresPersistedBody() async throws {
        let (context, project) = try makeContext()
        let session = DocumentSession(project: project, modelContext: context)

        let brep = try XCTUnwrap(OCCTKernel.primitiveShape(.box(width: 10, depth: 10, height: 10), placement: .identity))
        var body = Body(name: "Box", euclidMesh: Euclid.Mesh([]), revision: 1)
        XCTAssertTrue(body.adoptBRep(brep))
        session.perform(AddBodyCommand(body: body))
        session.save()

        session.perform(DeleteBodiesCommand(ids: [body.id], document: session.document))
        session.save()
        XCTAssertTrue(project.bodies.isEmpty)

        session.undo()
        XCTAssertEqual(session.document.bodies.count, 1)
        session.scheduleSave(delay: .milliseconds(10))
        await session.debugFlushScheduledSave()

        let reloaded = DocumentSession(project: project, modelContext: context)
        XCTAssertEqual(reloaded.document.bodies.count, 1)
        XCTAssertEqual(reloaded.document.bodies.first?.id, body.id)
        XCTAssertNotNil(reloaded.document.bodies.first?.brep)
    }

    func testSingleWriterLockSetsReadOnlyAndSkipsWritesUntilOwnerCloses() throws {
        let (context, project) = try makeContext()
        try context.save()

        let writer = DocumentSession(project: project, modelContext: context)
        XCTAssertFalse(writer.isReadOnly)

        let reader = DocumentSession(project: project, modelContext: context)
        XCTAssertTrue(reader.isReadOnly)

        let sketch = Sketch(name: "Ignored", plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(-1, -1), max: SIMD2(1, 1)),
        ])
        reader.perform(AddSketchCommand(sketch: sketch))
        reader.save()
        XCTAssertTrue(project.sketches.isEmpty, "read-only session must skip writes")

        // Closing the read-only session must not release the live writer's lock.
        reader.close()
        let secondReader = DocumentSession(project: project, modelContext: context)
        XCTAssertTrue(secondReader.isReadOnly)
        secondReader.close()

        writer.close()
        let nextWriter = DocumentSession(project: project, modelContext: context)
        XCTAssertFalse(nextWriter.isReadOnly)
        nextWriter.close()
    }

    func testUnsavedProjectsGetDistinctWriterKeys() throws {
        let (context, projectA) = try makeContext()
        let projectB = Project(name: "Save Test B")
        context.insert(projectB)
        let (otherContext, projectC) = try makeContext()

        let sessionA = DocumentSession(project: projectA, modelContext: context)
        defer { sessionA.close() }
        let sessionB = DocumentSession(project: projectB, modelContext: context)
        defer { sessionB.close() }
        let sessionC = DocumentSession(project: projectC, modelContext: otherContext)
        defer { sessionC.close() }

        XCTAssertFalse(sessionA.isReadOnly)
        XCTAssertFalse(sessionB.isReadOnly, "a different unsaved project in the same context must be writable")
        XCTAssertFalse(sessionC.isReadOnly, "an unsaved project in another container must be writable")

        let secondA = DocumentSession(project: projectA, modelContext: context)
        defer { secondA.close() }
        XCTAssertTrue(secondA.isReadOnly, "a second session on the same unsaved project must be read-only")
    }

    func testSaveMigratesUnsavedWriterKeyToSavedKey() throws {
        let (context, project) = try makeContext()
        let unsavedKey = DocumentSession.writerKey(for: project)
        guard case .unsaved = unsavedKey else {
            return XCTFail("fresh project should have an unsaved writer key, got \(unsavedKey)")
        }

        let writer = DocumentSession(project: project, modelContext: context)
        defer { writer.close() }
        XCTAssertFalse(writer.isReadOnly)
        XCTAssertTrue(DocumentSession.activeWriters.contains(unsavedKey))

        writer.save()

        let savedKey = DocumentSession.writerKey(for: project)
        guard case .saved = savedKey else {
            return XCTFail("saved project should have a saved writer key, got \(savedKey)")
        }
        XCTAssertTrue(DocumentSession.activeWriters.contains(savedKey))
        XCTAssertFalse(DocumentSession.activeWriters.contains(unsavedKey))

        let reader = DocumentSession(project: project, modelContext: context)
        defer { reader.close() }
        XCTAssertTrue(reader.isReadOnly)
    }

    func testCloseReleasesLockAndReacquireWriterLockReclaimsWhenFree() throws {
        let (context, project) = try makeContext()
        try context.save()

        let session = DocumentSession(project: project, modelContext: context)
        defer { session.close() }
        XCTAssertFalse(session.isReadOnly)
        XCTAssertTrue(session.holdsWriterLock)

        // Closing releases the lock so another session can take ownership.
        session.close()
        XCTAssertTrue(session.isReadOnly)
        XCTAssertFalse(session.holdsWriterLock)
        XCTAssertFalse(DocumentSession.activeWriters.contains(DocumentSession.writerKey(for: project)))

        let otherSession = DocumentSession(project: project, modelContext: context)
        XCTAssertFalse(otherSession.isReadOnly)
        XCTAssertTrue(otherSession.holdsWriterLock)

        // While another session holds the lock, reacquire stays read-only and skips writes.
        session.reacquireWriterLockIfNeeded()
        XCTAssertTrue(session.isReadOnly)
        XCTAssertFalse(session.holdsWriterLock)
        let sketch = Sketch(name: "Reclaimed", plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(-1, -1), max: SIMD2(1, 1)),
        ])
        session.perform(AddSketchCommand(sketch: sketch))
        session.save()
        XCTAssertTrue(project.sketches.isEmpty, "read-only session must skip writes while lock is held")

        // Once the other session closes, reacquire reclaims write access and persists.
        otherSession.close()
        session.reacquireWriterLockIfNeeded()
        XCTAssertFalse(session.isReadOnly)
        XCTAssertTrue(session.holdsWriterLock)
        session.save()
        XCTAssertEqual(project.sketches.count, 1)
    }

    func testSessionStartedReadOnlyStaysReadOnlyAfterOwnerClosesAndReacquireRuns() throws {
        let (context, project) = try makeContext()
        try context.save()

        let owner = DocumentSession(project: project, modelContext: context)
        defer { owner.close() }
        XCTAssertFalse(owner.isReadOnly)
        XCTAssertTrue(owner.holdsWriterLock)

        let reader = DocumentSession(project: project, modelContext: context)
        defer { reader.close() }
        XCTAssertTrue(reader.isReadOnly)
        XCTAssertFalse(reader.holdsWriterLock)

        // Even after the owner closes and reacquire is called, a session that
        // started read-only has a stale snapshot and must stay read-only.
        owner.close()
        reader.reacquireWriterLockIfNeeded()
        XCTAssertTrue(reader.isReadOnly)
        XCTAssertFalse(reader.holdsWriterLock)

        // Closing the read-only session and calling reacquire again must still stay read-only.
        reader.close()
        reader.reacquireWriterLockIfNeeded()
        XCTAssertTrue(reader.isReadOnly)
        XCTAssertFalse(reader.holdsWriterLock)

        let sketch = Sketch(name: "StaleOverwrite", plane: .ground, entities: [
            .rect(id: UUID(), min: SIMD2(-1, -1), max: SIMD2(1, 1)),
        ])
        reader.perform(AddSketchCommand(sketch: sketch))
        reader.save()
        XCTAssertTrue(project.sketches.isEmpty, "session started read-only must never overwrite after owner closes")
    }

    func testOnWillUndoOrRedoFiresBeforeStateRollsBack() throws {
        let (context, project) = try makeContext()
        let session = DocumentSession(project: project, modelContext: context)
        defer { session.close() }

        let sketch = Sketch(name: "S", plane: .ground)
        session.perform(AddSketchCommand(sketch: sketch))

        var events: [String] = []
        session.onWillUndoOrRedo = {
            events.append("will:\(session.document.sketches.count)")
        }

        session.undo()
        XCTAssertEqual(events, ["will:1"])
        XCTAssertTrue(session.document.sketches.isEmpty)

        session.redo()
        XCTAssertEqual(events, ["will:1", "will:0"])
        XCTAssertEqual(session.document.sketches.count, 1)
    }

    func testUnreadableFeatureOrderAndRollbackIndexPreservedAcrossSave() throws {
        let (context, project) = try makeContext()

        let f0 = FeatureNode(name: "F0", kind: .primitive(spec: .box(width: 2, depth: 2, height: 2), placement: .identity), outputBodyIDs: [BodyID()])
        let unreadableID = UUID()
        let f2 = FeatureNode(name: "F2", kind: .primitive(spec: .box(width: 3, depth: 3, height: 3), placement: .identity), outputBodyIDs: [BodyID()])
        let f3 = FeatureNode(name: "F3", kind: .primitive(spec: .box(width: 4, depth: 4, height: 4), placement: .identity), outputBodyIDs: [BodyID()])

        let pf0 = encodeFeature(f0, orderIndex: 0)
        let pf1 = PersistedFeature(
            featureID: unreadableID,
            orderIndex: 1,
            name: "FutureFeature",
            suppressed: false,
            kindData: Data("{\"unknownFutureKind\":true}".utf8),
            outputBodyIDData: Data("[]".utf8)
        )
        let pf2 = encodeFeature(f2, orderIndex: 2)
        let pf3 = encodeFeature(f3, orderIndex: 3)
        for pf in [pf0, pf1, pf2, pf3] {
            pf.project = project
            context.insert(pf)
        }
        // Active prefix on disk: F0, FutureFeature, F2 (F3 rolled back).
        project.rollbackIndex = 3
        try context.save()

        let session = DocumentSession(project: project, modelContext: context)
        defer { session.close() }
        XCTAssertEqual(session.document.features.nodes.map(\.id), [f0.id, f2.id, f3.id])
        XCTAssertEqual(session.document.features.rollbackIndex, 2)
        XCTAssertEqual(session.unreadableRows.features, [unreadableID])

        // Trigger a save without losing the interleaved order or rollback boundary.
        session.perform(AddSketchCommand(sketch: Sketch(name: "Pin", plane: .ground)))
        session.save()

        let sorted = project.features.sorted(by: { $0.orderIndex < $1.orderIndex })
        XCTAssertEqual(sorted.map(\.featureID), [f0.id.raw, unreadableID, f2.id.raw, f3.id.raw])
        XCTAssertEqual(sorted.map(\.orderIndex), [0, 1, 2, 3])
        XCTAssertEqual(project.rollbackIndex, 3)
    }

    func testEncodeFailurePreservesStoredBytesAndRecordsFailedField() throws {
        let (context, project) = try makeContext()
        let session = DocumentSession(project: project, modelContext: context)
        defer { session.close() }

        let feature = FeatureNode(
            name: "Box",
            kind: .primitive(spec: .box(width: 5, depth: 5, height: 5), placement: .identity),
            outputBodyIDs: [BodyID()]
        )
        session.perform(AppendFeatureCommand(node: feature, title: "Box"))
        let pin = PinnedMeasurement(
            kind: .distance,
            points: [.zero, SIMD3(5, 0, 0)]
        )
        session.perform(PinMeasurementCommand(measurement: pin))
        session.save()
        XCTAssertNil(session.lastSaveError)

        let originalKindData = try XCTUnwrap(project.features.first?.kindData)
        let originalPinnedData = try XCTUnwrap(project.pinnedMeasurementsData)
        XCTAssertFalse(originalKindData.isEmpty)

        // Force JSONEncoder failures via NaN while keeping valid rows untouched.
        session.preview { doc in
            doc.features.nodes[0].kind = .primitive(
                spec: .box(width: .nan, depth: 5, height: 5),
                placement: .identity
            )
            doc.pinnedMeasurements[0].points[1].x = .nan
        }
        session.save()

        XCTAssertEqual(project.features.first?.kindData, originalKindData)
        XCTAssertEqual(project.pinnedMeasurementsData, originalPinnedData)
        let saveError = try XCTUnwrap(session.lastSaveError)
        XCTAssertTrue(saveError.contains("feature parameters"), "expected readable field name in \(saveError)")
        XCTAssertTrue(saveError.contains("pinned measurements"), "expected readable field name in \(saveError)")
        XCTAssertFalse(saveError.contains("feature.kind"), "unexpected raw key in \(saveError)")
        XCTAssertFalse(saveError.contains("pinnedMeasurements"), "unexpected raw key in \(saveError)")
    }

    private func makeBoxNode(_ name: String) -> FeatureNode {
        FeatureNode(
            name: name,
            kind: .primitive(spec: .box(width: 2, depth: 2, height: 2), placement: .identity),
            outputBodyIDs: [BodyID()]
        )
    }

    func testMergeFeatureOrderEmptyTimeline() {
        let n0 = makeBoxNode("F0")
        let n1 = makeBoxNode("F1")

        let withNodes = DocumentSession.mergeFeatureOrder(
            timeline: [],
            unreadableBeforeMarker: [],
            nodes: [n0, n1],
            rollbackIndex: 1
        )
        XCTAssertEqual(withNodes.liveOrderIndices, [0, 1])
        XCTAssertTrue(withNodes.unreadableOrderIndices.isEmpty)
        XCTAssertEqual(withNodes.rollbackIndex, 1)

        let emptyAll = DocumentSession.mergeFeatureOrder(
            timeline: [],
            unreadableBeforeMarker: [],
            nodes: [],
            rollbackIndex: nil
        )
        XCTAssertTrue(emptyAll.liveOrderIndices.isEmpty)
        XCTAssertTrue(emptyAll.unreadableOrderIndices.isEmpty)
        XCTAssertNil(emptyAll.rollbackIndex)
    }

    func testMergeFeatureOrderLeadingUnreadableRows() {
        let u0 = UUID()
        let u1 = UUID()
        let n0 = makeBoxNode("F0")
        let n1 = makeBoxNode("F1")

        let merged = DocumentSession.mergeFeatureOrder(
            timeline: [
                .unreadable(u0),
                .unreadable(u1),
                .readable(n0.id.raw),
                .readable(n1.id.raw),
            ],
            unreadableBeforeMarker: [u0],
            nodes: [n0, n1],
            rollbackIndex: 0
        )
        XCTAssertEqual(merged.liveOrderIndices, [2, 3])
        XCTAssertEqual(merged.unreadableOrderIndices, [u0: 0, u1: 1])
        XCTAssertEqual(merged.rollbackIndex, 1)

        let noMarker = DocumentSession.mergeFeatureOrder(
            timeline: [
                .unreadable(u0),
                .unreadable(u1),
                .readable(n0.id.raw),
            ],
            unreadableBeforeMarker: [],
            nodes: [n0],
            rollbackIndex: nil
        )
        XCTAssertEqual(noMarker.liveOrderIndices, [2])
        XCTAssertEqual(noMarker.unreadableOrderIndices, [u0: 0, u1: 1])
        XCTAssertNil(noMarker.rollbackIndex)
    }

    func testMergeFeatureOrderInterleavedUnreadableRowsBeforeAndAfterRollbackMarker() {
        let uBefore = UUID()
        let uBoundaryBefore = UUID()
        let uBoundaryAfter = UUID()
        let uAfter = UUID()
        let n0 = makeBoxNode("F0")
        let n1 = makeBoxNode("F1")
        let n2 = makeBoxNode("F2")

        let timeline: [DocumentSession.FeatureTimelineSlot] = [
            .readable(n0.id.raw),
            .unreadable(uBefore),
            .unreadable(uBoundaryBefore),
            .unreadable(uBoundaryAfter),
            .readable(n1.id.raw),
            .unreadable(uAfter),
            .readable(n2.id.raw),
        ]

        // Marker after n0 (mem rollbackIndex == 1): uBefore + uBoundaryBefore stay active,
        // while uBoundaryAfter + n1 + uAfter + n2 remain rolled back.
        let splitAtBoundary = DocumentSession.mergeFeatureOrder(
            timeline: timeline,
            unreadableBeforeMarker: [uBefore, uBoundaryBefore],
            nodes: [n0, n1, n2],
            rollbackIndex: 1
        )
        XCTAssertEqual(splitAtBoundary.liveOrderIndices, [0, 4, 6])
        XCTAssertEqual(splitAtBoundary.unreadableOrderIndices, [
            uBefore: 1,
            uBoundaryBefore: 2,
            uBoundaryAfter: 3,
            uAfter: 5,
        ])
        XCTAssertEqual(splitAtBoundary.rollbackIndex, 3)

        // Marker after n1 (mem rollbackIndex == 2) with uAfter after the marker.
        let afterN1 = DocumentSession.mergeFeatureOrder(
            timeline: timeline,
            unreadableBeforeMarker: [uBefore, uBoundaryBefore, uBoundaryAfter],
            nodes: [n0, n1, n2],
            rollbackIndex: 2
        )
        XCTAssertEqual(afterN1.liveOrderIndices, [0, 4, 6])
        XCTAssertEqual(afterN1.unreadableOrderIndices, [
            uBefore: 1,
            uBoundaryBefore: 2,
            uBoundaryAfter: 3,
            uAfter: 5,
        ])
        XCTAssertEqual(afterN1.rollbackIndex, 5)
    }

    func testMergeFeatureOrderDeletedAnchorReanchorsToPreviousSurvivingNode() {
        let uFirst = UUID()
        let uMid = UUID()
        let n0 = makeBoxNode("F0")
        let n1 = makeBoxNode("F1")
        let n2 = makeBoxNode("F2")

        let timeline: [DocumentSession.FeatureTimelineSlot] = [
            .readable(n0.id.raw),
            .unreadable(uFirst),
            .readable(n1.id.raw),
            .unreadable(uMid),
            .readable(n2.id.raw),
        ]

        // Delete n1 (the anchor for uMid): uMid re-anchors after n0 without
        // colliding with any live orderIndex.
        let afterDeleteMiddle = DocumentSession.mergeFeatureOrder(
            timeline: timeline,
            unreadableBeforeMarker: [uFirst, uMid],
            nodes: [n0, n2],
            rollbackIndex: 1
        )
        XCTAssertEqual(afterDeleteMiddle.liveOrderIndices, [0, 3])
        XCTAssertEqual(afterDeleteMiddle.unreadableOrderIndices, [uFirst: 1, uMid: 2])
        XCTAssertEqual(afterDeleteMiddle.rollbackIndex, 3)

        // Delete n0 (the first anchor): uFirst becomes leading, uMid follows n1.
        let afterDeleteFirst = DocumentSession.mergeFeatureOrder(
            timeline: timeline,
            unreadableBeforeMarker: [uFirst],
            nodes: [n1, n2],
            rollbackIndex: 0
        )
        XCTAssertEqual(afterDeleteFirst.liveOrderIndices, [1, 3])
        XCTAssertEqual(afterDeleteFirst.unreadableOrderIndices, [uFirst: 0, uMid: 2])
        XCTAssertEqual(afterDeleteFirst.rollbackIndex, 1)
    }
}
#endif
