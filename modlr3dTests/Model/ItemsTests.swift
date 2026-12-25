//
//  ItemsTests.swift
//  modlr3dTests
//
//  Phase A8: Items Manager model — visibility/rename/delete commands and
//  backward-compatible decoding of the new isHidden/name fields.
//

import XCTest
import simd
@testable import modlr3d

final class ItemsTests: XCTestCase {

    private func makeDocument() -> DesignDocument {
        var document = DesignDocument()
        let body = Body(
            name: "Box",
            euclidMesh: .primitive(.box(width: 1, depth: 1, height: 1)),
            revision: document.nextRevision()
        )
        document.bodies.append(body)
        document.sketches.append(Sketch(name: "Sketch 1", plane: .ground))
        document.planes.append(ConstructionPlane(plane: .ground, size: 4))
        return document
    }

    // MARK: - Visibility

    func testSetItemVisibilityAppliesAndReverts() {
        var document = makeDocument()
        let refs: [DocumentItemRef] = [
            .body(document.bodies[0].id),
            .sketch(document.sketches[0].id),
            .plane(document.planes[0].id),
        ]
        for ref in refs {
            let command = SetItemVisibilityCommand(item: ref, isHidden: true)
            command.apply(to: &document)
        }
        XCTAssertTrue(document.bodies[0].isHidden)
        XCTAssertTrue(document.sketches[0].isHidden)
        XCTAssertTrue(document.planes[0].isHidden)

        for ref in refs {
            SetItemVisibilityCommand(item: ref, isHidden: true).revert(in: &document)
        }
        XCTAssertFalse(document.bodies[0].isHidden)
        XCTAssertFalse(document.sketches[0].isHidden)
        XCTAssertFalse(document.planes[0].isHidden)
    }

    // MARK: - Rename

    func testRenameItemAppliesAndReverts() {
        var document = makeDocument()
        let bodyRename = RenameItemCommand(
            item: .body(document.bodies[0].id), before: "Box", after: "Housing"
        )
        bodyRename.apply(to: &document)
        XCTAssertEqual(document.bodies[0].name, "Housing")
        bodyRename.revert(in: &document)
        XCTAssertEqual(document.bodies[0].name, "Box")

        let sketchRename = RenameItemCommand(
            item: .sketch(document.sketches[0].id), before: "Sketch 1", after: "Base Profile"
        )
        sketchRename.apply(to: &document)
        XCTAssertEqual(document.sketches[0].name, "Base Profile")
        sketchRename.revert(in: &document)
        XCTAssertEqual(document.sketches[0].name, "Sketch 1")
    }

    // MARK: - Delete sketch/plane

    func testDeleteSketchCommandRestoresOrdering() {
        var document = makeDocument()
        document.sketches.append(Sketch(name: "Sketch 2", plane: .worldXY))
        let firstID = document.sketches[0].id

        guard let command = DeleteSketchCommand(id: firstID, document: document) else {
            return XCTFail("Command should resolve the sketch")
        }
        command.apply(to: &document)
        XCTAssertEqual(document.sketches.map(\.name), ["Sketch 2"])
        command.revert(in: &document)
        XCTAssertEqual(document.sketches.map(\.name), ["Sketch 1", "Sketch 2"])
        XCTAssertEqual(document.sketches[0].id, firstID)
    }

    func testDeletePlaneCommandAppliesAndReverts() {
        var document = makeDocument()
        let id = document.planes[0].id
        guard let command = DeletePlaneCommand(id: id, document: document) else {
            return XCTFail("Command should resolve the plane")
        }
        command.apply(to: &document)
        XCTAssertTrue(document.planes.isEmpty)
        command.revert(in: &document)
        XCTAssertEqual(document.planes.first?.id, id)
    }

    // MARK: - Backward-compatible decoding (pre-A8 documents)

    func testSketchDecodesWithoutNameAndHiddenFields() throws {
        let legacy = Sketch(plane: .ground, entities: [
            .circle(id: UUID(), center: .zero, radius: 2),
        ])
        // Strip the new fields to simulate a pre-A8 payload.
        var json = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(legacy)
        ) as! [String: Any]
        json.removeValue(forKey: "name")
        json.removeValue(forKey: "isHidden")
        let data = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(Sketch.self, from: data)
        XCTAssertEqual(decoded.id, legacy.id)
        XCTAssertEqual(decoded.name, "Sketch")
        XCTAssertFalse(decoded.isHidden)
        XCTAssertEqual(decoded.entities, legacy.entities)
    }

    func testConstructionPlaneDecodesWithoutHiddenField() throws {
        let legacy = ConstructionPlane(plane: .ground, size: 6)
        var json = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(legacy)
        ) as! [String: Any]
        json.removeValue(forKey: "isHidden")
        let data = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(ConstructionPlane.self, from: data)
        XCTAssertEqual(decoded.id, legacy.id)
        XCTAssertEqual(decoded.size, 6)
        XCTAssertFalse(decoded.isHidden)
    }

    func testVisibilityRoundTripsThroughCodable() throws {
        var sketch = Sketch(name: "Sketch 3", plane: .ground)
        sketch.isHidden = true
        let decoded = try JSONDecoder().decode(
            Sketch.self, from: JSONEncoder().encode(sketch)
        )
        XCTAssertEqual(decoded.name, "Sketch 3")
        XCTAssertTrue(decoded.isHidden)
    }

    // MARK: - Naming

    func testACopyCountsOnFromANumberedName() {
        var document = DesignDocument()
        func add(_ name: String) {
            document.bodies.append(Body(id: BodyID(), name: name, transform: .identity, primitive: nil,
                                        render: RenderMesh(positions: [], normals: [], indices: []), revision: 1))
        }
        XCTAssertEqual(document.uniqueBodyName(base: "Bracket"), "Bracket", "free: kept as it is")
        add("Bracket")
        XCTAssertEqual(document.uniqueBodyName(base: "Bracket"), "Bracket 2")
        add("Body 1")
        XCTAssertEqual(document.uniqueBodyName(base: "Body 1"), "Body 2", "not Body 1 2")
        add("Body 2")
        XCTAssertEqual(document.uniqueBodyName(base: "Body 1"), "Body 3")
        add("7")
        XCTAssertEqual(document.uniqueBodyName(base: "7"), "7 2", "a name that is only a number")
        add("Bracket 2")
        XCTAssertEqual(document.uniqueBodyName(base: "Bracket 2"), "Bracket 3", "a copy of a copy")
    }

    private func plainBody(_ name: String, id: BodyID = BodyID()) -> Body {
        Body(id: id, name: name, transform: .identity, primitive: nil,
             render: RenderMesh(positions: [], normals: [], indices: []), revision: 1)
    }

    func testANumberThatBelongsToTheNameIsKept() {
        var document = DesignDocument()
        for expected in ["Screw 10", "Screw 10 2", "Screw 10 3"] {
            let name = document.uniqueBodyName(base: "Screw 10")
            XCTAssertEqual(name, expected, "parts of one name, not Screw 11")
            document.bodies.append(plainBody(name))
        }
        XCTAssertEqual(document.uniqueBodyName(base: "Screw 10 2"), "Screw 10 4")
    }

    func testACopyLeavesARolledBackBodyItsNumber() {
        var document = DesignDocument()
        document.bodies = [plainBody("Body 1")]
        document.removedBodyNames[BodyID()] = "Body 2"
        XCTAssertEqual(document.uniqueBodyName(base: "Body 1"), "Body 3")
        XCTAssertEqual(document.uniqueBodyName(base: "Body 2"), "Body 2", "cut and pasted: its own name")
    }

    /// Deleted, brought back by an undo and renamed: its old number is free.
    func testABodyBroughtBackByAnUndoFreesTheNameItHad() {
        var document = DesignDocument()
        let id = BodyID()
        document.bodies = [plainBody("Body 1"), plainBody("Body 2", id: id)]
        let delete = DeleteBodiesCommand(ids: [id], document: document)
        delete.apply(to: &document)
        XCTAssertEqual(document.newBodyName(for: BodyID(), taken: ["Body 1"]), "Body 3", "gone: kept for it")
        delete.revert(in: &document)
        RenameItemCommand(item: .body(id), before: "Body 2", after: "Lid").apply(to: &document)
        XCTAssertEqual(document.newBodyName(for: BodyID(), taken: Set(document.bodies.map(\.name))), "Body 2")
        XCTAssertEqual(document.uniqueBodyName(base: "Body 1"), "Body 2")
    }

    /// Only what a step can make again is worth saving.
    func testReturningNamesAreThoseOfAbsentBodiesTheHistoryMakes() {
        var document = DesignDocument()
        let gone = BodyID(), here = BodyID(), stray = BodyID()
        document.features.nodes = [FeatureNode(
            name: "Box", kind: .primitive(spec: .box(width: 1, depth: 1, height: 1), placement: .identity),
            outputBodyIDs: [gone, here])]
        document.bodies = [plainBody("Body 1", id: here)]
        document.removedBodyNames = [gone: "Bracket", here: "Old", stray: "Body 9"]
        XCTAssertEqual(document.returningBodyNames, [gone: "Bracket"])
    }

    func testToolBodiesAreNamedBodyAndNumbered() {
        var document = DesignDocument()
        XCTAssertEqual(document.newBodyName(for: BodyID(), taken: []), "Body 1")
        XCTAssertEqual(document.newBodyName(for: BodyID(), taken: ["Body 1", "Body 2", "Loft"]), "Body 3")

        // One that was here before comes back under its name, if it is free.
        let id = BodyID()
        document.bodies = [Body(id: id, name: "Bracket", transform: .identity, primitive: nil,
                                render: RenderMesh(positions: [], normals: [], indices: []), revision: 1)]
        DeleteBodiesCommand(ids: [id], document: document).apply(to: &document)
        XCTAssertEqual(document.newBodyName(for: id, taken: []), "Bracket")
        XCTAssertEqual(document.newBodyName(for: id, taken: ["Bracket"]), "Body 1")

        // A number a removed body had is kept for it.
        document.removedBodyNames[id] = "Body 2"
        XCTAssertEqual(document.newBodyName(for: BodyID(), taken: ["Body 1"]), "Body 3")
        XCTAssertEqual(document.newBodyName(for: id, taken: ["Body 1"]), "Body 2")
    }

    func testAnAxisNeverRepeatsAName() throws {
        var document = DesignDocument()
        XCTAssertEqual(document.uniqueAxisName(), "Axis 1")
        // "Axis 1" was deleted: counting the axes would give "Axis 2" again.
        document.axes = [try XCTUnwrap(ConstructionAxis(origin: .zero, direction: SIMD3(0, 1, 0), name: "Axis 2"))]
        XCTAssertEqual(document.uniqueAxisName(), "Axis 1")
        document.axes.append(try XCTUnwrap(ConstructionAxis(origin: .zero, direction: SIMD3(1, 0, 0), name: "Axis 1")))
        XCTAssertEqual(document.uniqueAxisName(), "Axis 3")
    }

    func testReplayedBodiesTakeTheirNamesHereOrANumber() {
        func body(_ name: String, id: BodyID = BodyID()) -> Body {
            Body(id: id, name: name, transform: .identity, primitive: nil,
                 render: RenderMesh(positions: [], normals: [], indices: []), revision: 1)
        }
        var document = DesignDocument()
        let kept = body("Bracket"), other = body("Body 1")
        document.bodies = [kept, other]
        // As a replay names them: the first is still here, two were used up.
        let named = document.named([body("Extrude", id: kept.id), body("Extrude"), body("Extrude")])
        XCTAssertEqual(named.map(\.name), ["Bracket", "Body 2", "Body 3"])
    }

    func testUniqueSketchNameNumbersFromOne() {
        var document = DesignDocument()
        XCTAssertEqual(document.uniqueSketchName(), "Sketch 1")
        document.sketches.append(Sketch(name: "Sketch 1", plane: .ground))
        XCTAssertEqual(document.uniqueSketchName(), "Sketch 2")
    }
}
