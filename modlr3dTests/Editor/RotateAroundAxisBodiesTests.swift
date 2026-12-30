//
//  RotateAroundAxisBodiesTests.swift
//  modlr3dTests
//
//  Pure-value geometry, copy payload, angle predicate, and single-undo
//  tests for Rotate Around Axis on bodies.
//

import XCTest
import simd
@testable import modlr3d

final class RotateAroundAxisBodiesTests: XCTestCase {

    private func assertEqual(
        _ a: SIMD3<Double>,
        _ b: SIMD3<Double>,
        accuracy: Double = 1e-9,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(a.x, b.x, accuracy: accuracy, message, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: accuracy, message, file: file, line: line)
        XCTAssertEqual(a.z, b.z, accuracy: accuracy, message, file: file, line: line)
    }

    private func makeBoxBody(name: String, translation: SIMD3<Double>) -> Body {
        var transform = Transform3D.identity
        transform.translation = translation
        return Body(
            name: name,
            transform: transform,
            euclidMesh: .primitive(.box(width: 2, depth: 2, height: 2)),
            revision: 1
        )
    }

    func testRotateTransform90DegreesAboutOffCenterZAxis() {
        var transform = Transform3D.identity
        transform.translation = SIMD3(14, 0, 2)

        let rotated = RotateAroundAxisBuild.rotateTransform(
            transform,
            point: SIMD3(10, 0, 0),
            direction: SIMD3(0, 0, 1),
            angleDegrees: 90
        )

        // (14, 0, 2) - (10, 0, 0) = (4, 0, 2); +90 deg about +Z -> (0, 4, 2) -> (10, 4, 2)
        assertEqual(rotated.translation, SIMD3(10, 4, 2))
        assertEqual(rotated.rotation.act(SIMD3(1, 0, 0)), SIMD3(0, 1, 0))
        assertEqual(rotated.rotation.act(SIMD3(0, 1, 0)), SIMD3(-1, 0, 0))
        XCTAssertEqual(rotated.scale, 1, accuracy: 1e-12)
    }

    @MainActor
    func testRotateTwoBodiesAboutSharedEdgeLineAndUndoRestoresBoth() throws {
        var document = DesignDocument()
        let a = makeBoxBody(name: "Box A", translation: SIMD3(2, 0, 0))
        let b = makeBoxBody(name: "Box B", translation: SIMD3(0, 2, 0))
        document.bodies = [a, b]

        let edgePoint = SIMD3<Double>(1, 1, 0)
        let edgeDirection = SIMD3<Double>(0, 0, 1)
        let before: [BodyID: Transform3D] = [
            a.id: a.transform,
            b.id: b.transform,
        ]
        let after: [BodyID: Transform3D] = [
            a.id: RotateAroundAxisBuild.rotateTransform(
                a.transform, point: edgePoint, direction: edgeDirection, angleDegrees: 90
            ),
            b.id: RotateAroundAxisBuild.rotateTransform(
                b.transform, point: edgePoint, direction: edgeDirection, angleDegrees: 90
            ),
        ]

        // (2,0,0) around (1,1,0) by +90 deg Z: rel (1,-1,0) -> (1,1,0) -> world (2,2,0)
        assertEqual(try XCTUnwrap(after[a.id]).translation, SIMD3(2, 2, 0))
        // (0,2,0) around (1,1,0) by +90 deg Z: rel (-1,1,0) -> (-1,-1,0) -> world (0,0,0)
        assertEqual(try XCTUnwrap(after[b.id]).translation, SIMD3(0, 0, 0))

        let stack = UndoStack()
        stack.perform(
            TransformBodiesCommand(title: "Rotate Around Axis", before: before, after: after),
            on: &document
        )
        assertEqual(try XCTUnwrap(document.body(with: a.id)).transform.translation, SIMD3(2, 2, 0))
        assertEqual(try XCTUnwrap(document.body(with: b.id)).transform.translation, SIMD3(0, 0, 0))
        XCTAssertEqual(stack.undoCommands.count, 1)

        stack.undo(on: &document)
        assertEqual(try XCTUnwrap(document.body(with: a.id)).transform.translation, SIMD3(2, 0, 0))
        assertEqual(try XCTUnwrap(document.body(with: b.id)).transform.translation, SIMD3(0, 2, 0))
        XCTAssertEqual(stack.undoCommands.count, 0)
    }

    @MainActor
    func testBodyCopyPayloadLeavesSourceUnchangedAndProducesRotatedClone() {
        var source = makeBoxBody(name: "Bracket", translation: SIMD3(5, 0, 0))
        source.material = BodyMaterialSpec(baseColor: SIMD4(0.2, 0.4, 0.8, 1))

        let payload = RotateAroundAxisBuild.BodyCopyPayload.make(
            from: source,
            copyName: "Bracket 1",
            revision: 42,
            point: .zero,
            direction: SIMD3(0, 0, 1),
            angleDegrees: -90
        )

        XCTAssertEqual(payload.sourceID, source.id)
        XCTAssertEqual(payload.name, "Bracket 1")
        XCTAssertNotEqual(payload.body.id, source.id)
        XCTAssertEqual(payload.body.name, "Bracket 1")
        XCTAssertEqual(payload.body.meshRevision, 42)
        XCTAssertEqual(payload.body.material, source.material)
        assertEqual(source.transform.translation, SIMD3(5, 0, 0))
        assertEqual(payload.transform.translation, SIMD3(0, -5, 0))
        assertEqual(payload.body.transform.translation, SIMD3(0, -5, 0))

        // Composite copy commit undoes cleanly in a single step.
        var document = DesignDocument()
        document.bodies = [source]
        let stack = UndoStack()
        stack.perform(
            CompositeCommand(title: "Rotate Around Axis", commands: [
                AddBodyCommand(body: payload.body, title: "Rotate Around Axis"),
            ]),
            on: &document
        )
        XCTAssertEqual(document.bodies.count, 2)
        stack.undo(on: &document)
        XCTAssertEqual(document.bodies.count, 1)
        XCTAssertEqual(document.bodies[0].id, source.id)
    }

    func testIsNoChangeAngleAndNormalizedDegrees() {
        XCTAssertTrue(RotateAroundAxisBuild.isNoChangeAngle(0))
        XCTAssertTrue(RotateAroundAxisBuild.isNoChangeAngle(360))
        XCTAssertTrue(RotateAroundAxisBuild.isNoChangeAngle(-360))
        XCTAssertTrue(RotateAroundAxisBuild.isNoChangeAngle(720))
        XCTAssertFalse(RotateAroundAxisBuild.isNoChangeAngle(0.5))
        XCTAssertFalse(RotateAroundAxisBuild.isNoChangeAngle(-45))

        XCTAssertEqual(RotateAroundAxisBuild.normalizedDegrees(450), 360)
        XCTAssertEqual(RotateAroundAxisBuild.normalizedDegrees(-450), -360)
        XCTAssertEqual(RotateAroundAxisBuild.normalizedDegrees(.nan), 0)
        XCTAssertEqual(RotateAroundAxisBuild.normalizedDegrees(-45), -45)
    }
}
