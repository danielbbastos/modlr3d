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
}
#endif
