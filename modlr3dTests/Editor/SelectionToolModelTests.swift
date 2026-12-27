//
//  SelectionToolModelTests.swift
//  modlr3dTests
//
//  Unit tests for the contextual selection tool rail rules, selection count
//  formatting, viewport plane/mixed picking, construction seeding, and cancel
//  behaviour.
//

import XCTest
import SwiftData
import simd
import Euclid
@testable import modlr3d

@MainActor
final class SelectionToolModelTests: XCTestCase {

    /// See SelectionTests.retainedViewModels: MainActor class dealloc inside
    /// an XCTest invocation crashes the simulator runtime, so view models
    /// leak deliberately.
    private static var retainedViewModels: [EditorViewModel] = []

    private func makeViewModel() throws -> EditorViewModel {
        let schema = Schema([
            Project.self,
            PersistedBody.self,
            PersistedSketch.self,
            PersistedPlane.self,
            PersistedImage.self,
            PersistedSymbol.self,
        ])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let project = Project(name: "Selection Tool Model Test")
        context.insert(project)
        let vm = EditorViewModel(project: project, modelContext: context)
        Self.retainedViewModels.append(vm)
        return vm
    }

    @discardableResult
    private func addBox(_ vm: EditorViewModel, name: String, at translation: SIMD3<Double>) -> Body {
        var transform = Transform3D.identity
        transform.translation = translation
        var document = vm.session.document
        let body = Body(
            name: name,
            transform: transform,
            euclidMesh: .primitive(.box(width: 2, depth: 2, height: 2)),
            revision: document.nextRevision()
        )
        vm.session.perform(AddBodyCommand(body: body))
        return body
    }

    // MARK: - SelectionCountText

    func testSelectionCountTextWithPlanesAndShapes() {
        XCTAssertNil(SelectionCountText.text(planes: 0, shapes: 0, edges: 0, faces: 0, bodies: 0))
        XCTAssertEqual(SelectionCountText.text(planes: 1, shapes: 0, edges: 0, faces: 0, bodies: 0), "1 plane")
        XCTAssertEqual(SelectionCountText.text(planes: 2, shapes: 0, edges: 0, faces: 0, bodies: 0), "2 planes")
        XCTAssertEqual(SelectionCountText.text(planes: 0, shapes: 1, edges: 0, faces: 0, bodies: 0), "1 shape")
        XCTAssertEqual(SelectionCountText.text(planes: 0, shapes: 3, edges: 0, faces: 0, bodies: 0), "3 shapes")
        XCTAssertEqual(
            SelectionCountText.text(planes: 1, shapes: 2, edges: 1, faces: 3, bodies: 2),
            "1 plane, 2 shapes, 1 edge, 3 faces, 2 bodies"
        )
        XCTAssertEqual(SelectionCountText.text(edges: 2, faces: 1, bodies: 1), "2 edges, 1 face, 1 body")
    }

    // MARK: - Pure SelectionToolRules

    func testEmptySelectionReturnsNoTools() {
        let context = SelectionToolContext(totalBodyCount: 4, visibleBodyCount: 4, canMirror: true)
        XCTAssertFalse(context.hasSelection)
        XCTAssertEqual(SelectionToolRules.tools(for: context), [])
    }

    func testPlaneOnlyRules() {
        let context = SelectionToolContext(planeCount: 1)
        XCTAssertEqual(
            SelectionToolRules.tools(for: context),
            [.sketch, .axisPerpToFace, .planeOffset, .text, .planeParallelToFace, .planeMidplane, .axisTwoPlanes]
        )
    }

    func testSingleBodyOnlyRulesHideMultiBodyTools() {
        let context = SelectionToolContext(
            bodyCount: 1,
            totalBodyCount: 1,
            visibleBodyCount: 1,
            canMirror: true,
            canPatternLinear: true,
            canPatternCircular: true,
            canPatternAlongPath: true
        )
        let tools = SelectionToolRules.tools(for: context)
        XCTAssertEqual(tools, [
            .scale, .patternLinear, .patternCircular, .patternAlongPath,
            .fillet, .chamfer, .shell,
            .visualize, .newDrawing, .move, .rotate, .mirror,
            .split, .imprintEdge, .replaceFace, .deleteFace,
        ])
        XCTAssertFalse(tools.contains(.align))
        XCTAssertFalse(tools.contains(.union))
        XCTAssertFalse(tools.contains(.subtract))
        XCTAssertFalse(tools.contains(.intersect))
    }

    func testTwoBodiesRulesIncludeMultiBodyAndHideSingleBodyTools() {
        let context = SelectionToolContext(
            bodyCount: 2,
            totalBodyCount: 2,
            visibleBodyCount: 2,
            canMirror: true,
            canPatternLinear: true,
            canPatternCircular: true,
            canPatternAlongPath: true
        )
        let tools = SelectionToolRules.tools(for: context)
        XCTAssertEqual(tools, [
            .scale, .patternLinear, .patternCircular, .patternAlongPath, .align,
            .visualize, .newDrawing, .move, .rotate, .mirror,
            .union, .subtract, .intersect,
        ])
        XCTAssertFalse(tools.contains(.fillet))
        XCTAssertFalse(tools.contains(.chamfer))
        XCTAssertFalse(tools.contains(.shell))
        XCTAssertFalse(tools.contains(.split))
        XCTAssertFalse(tools.contains(.imprintEdge))
        XCTAssertFalse(tools.contains(.replaceFace))
        XCTAssertFalse(tools.contains(.deleteFace))
    }

    func testShapeOnlyRulesForClosedAndOpenSelections() {
        let oneClosed = SelectionToolContext(
            sketchEntityCount: 1,
            closedShapeSketchCount: 1,
            closedShapeCount: 1,
            hasSingleSketchCurve: true,
            canMirror: true
        )
        XCTAssertEqual(
            SelectionToolRules.tools(for: oneClosed),
            [.extrude, .revolve, .sweep, .loft, .move, .rotate, .mirror, .planeOnCurve]
        )

        let twoClosedSameSketch = SelectionToolContext(
            sketchEntityCount: 2,
            closedShapeSketchCount: 1,
            closedShapeCount: 2,
            canMirror: true
        )
        XCTAssertEqual(
            SelectionToolRules.tools(for: twoClosedSameSketch),
            [.extrude, .loft, .move, .rotate, .mirror]
        )

        let twoClosedDifferentSketches = SelectionToolContext(
            sketchEntityCount: 2,
            closedShapeSketchCount: 2,
            closedShapeCount: 2,
            canMirror: false
        )
        XCTAssertEqual(
            SelectionToolRules.tools(for: twoClosedDifferentSketches),
            [.loft, .move, .rotate]
        )

        let singleLine = SelectionToolContext(
            sketchEntityCount: 1,
            hasSingleSketchLine: true,
            hasSingleSketchCurve: true,
            canMirror: true
        )
        XCTAssertEqual(
            SelectionToolRules.tools(for: singleLine),
            [.move, .rotate, .mirror, .axisAlongEdge, .planePerpToEdge, .planeThroughEdgeAtAngle, .planeOnCurve]
        )
    }

    func testMixedSelectionRulesAndActiveToolInclusion() {
        let planeAndBody = SelectionToolContext(
            bodyCount: 1,
            totalBodyCount: 2,
            visibleBodyCount: 2,
            planeCount: 1,
            canMirror: true,
            canPatternLinear: true,
            canPatternCircular: true,
            canPatternAlongPath: true
        )
        XCTAssertEqual(
            SelectionToolRules.tools(for: planeAndBody),
            [.scale, .patternLinear, .patternCircular, .align, .mirror, .split, .newDrawing, .move, .rotate]
        )

        let shapeAndBody = SelectionToolContext(
            bodyCount: 1,
            totalBodyCount: 1,
            visibleBodyCount: 1,
            sketchEntityCount: 1,
            closedShapeSketchCount: 1,
            closedShapeCount: 1,
            canMirror: true
        )
        XCTAssertEqual(
            SelectionToolRules.tools(for: shapeAndBody),
            [.scale, .mirror, .split, .imprintEdge, .newDrawing, .move, .rotate]
        )

        let pickedFacesLoft = SelectionToolContext(pickedFaceCount: 2, canLoftPickedFaces: true)
        XCTAssertEqual(SelectionToolRules.tools(for: pickedFacesLoft), [.loft])

        let activeIncluded = SelectionToolContext(planeCount: 1, activeTool: .rotate)
        XCTAssertTrue(SelectionToolRules.tools(for: activeIncluded).contains(.rotate))
    }

    // MARK: - EditorViewModel Integration

    func testViewportTapSelectsConstructionPlaneAndExposesPlaneTools() throws {
        let vm = try makeViewModel()
        let plane = ConstructionPlane(plane: .offsetGround(y: 5), size: 20)
        vm.session.perform(AddConstructionPlaneCommand(plane: plane))

        vm.handle(.tap(ray: Ray(origin: SIMD3(0, 20, 0), direction: SIMD3(0, -1, 0))))

        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(vm.selectedPlane?.id, plane.id)
        XCTAssertEqual(vm.selectionCountText, "1 plane")
        XCTAssertEqual(vm.selectionRailSubtitle, "1 plane")
        XCTAssertTrue(vm.showsSelectionToolRail)
        XCTAssertEqual(
            SelectionToolRules.tools(for: vm.selectionToolContext),
            [.sketch, .axisPerpToFace, .planeOffset, .text, .planeParallelToFace, .planeMidplane, .axisTwoPlanes]
        )
    }

    func testBodySelectionContextForOneAndTwoBodies() throws {
        let vm = try makeViewModel()
        let a = addBox(vm, name: "Box A", at: .zero)

        vm.selection = [a.id]
        vm.updateModeForSelection()
        let oneTools = SelectionToolRules.tools(for: vm.selectionToolContext)
        XCTAssertEqual(vm.selectionRailSubtitle, "Box A")
        XCTAssertTrue(oneTools.contains(.scale))
        XCTAssertTrue(oneTools.contains(.patternLinear))
        XCTAssertTrue(oneTools.contains(.fillet))
        XCTAssertTrue(oneTools.contains(.chamfer))
        XCTAssertTrue(oneTools.contains(.shell))
        XCTAssertTrue(oneTools.contains(.visualize))
        XCTAssertTrue(oneTools.contains(.newDrawing))
        XCTAssertTrue(oneTools.contains(.move))
        XCTAssertTrue(oneTools.contains(.rotate))
        XCTAssertTrue(oneTools.contains(.mirror))
        XCTAssertTrue(oneTools.contains(.split))
        XCTAssertTrue(oneTools.contains(.imprintEdge))
        XCTAssertFalse(oneTools.contains(.align))
        XCTAssertFalse(oneTools.contains(.union))
        XCTAssertFalse(oneTools.contains(.subtract))
        XCTAssertFalse(oneTools.contains(.intersect))

        let b = addBox(vm, name: "Box B", at: SIMD3(10, 0, 0))
        vm.selection = [a.id, b.id]
        vm.updateModeForSelection()
        let twoTools = SelectionToolRules.tools(for: vm.selectionToolContext)
        XCTAssertEqual(vm.selectionRailSubtitle, "2 bodies")
        XCTAssertFalse(twoTools.contains(.fillet))
        XCTAssertFalse(twoTools.contains(.chamfer))
        XCTAssertFalse(twoTools.contains(.shell))
        XCTAssertFalse(twoTools.contains(.split))
        XCTAssertFalse(twoTools.contains(.imprintEdge))
        XCTAssertTrue(twoTools.contains(.align))
        XCTAssertTrue(twoTools.contains(.union))
        XCTAssertTrue(twoTools.contains(.subtract))
        XCTAssertTrue(twoTools.contains(.intersect))
    }

    func testSketchShapesInModelModeAndConstructionSeeding() throws {
        let vm = try makeViewModel()
        let circleID = UUID()
        let lineID = UUID()
        let arcID = UUID()
        let sketch = Sketch(name: "S", plane: .ground, entities: [
            .circle(id: circleID, center: SIMD2(0, 0), radius: 3),
            .line(id: lineID, a: SIMD2(10, 0), b: SIMD2(20, 0)),
            .arc(id: arcID, center: SIMD2(30, 0), radius: 4, startAngle: 0, endAngle: .pi / 2),
        ])
        vm.session.perform(AddSketchCommand(sketch: sketch))

        vm.selectedSketchEntityIDs = [circleID]
        let closedTools = SelectionToolRules.tools(for: vm.selectionToolContext)
        XCTAssertEqual(vm.selectionCountText, "1 shape")
        XCTAssertTrue(closedTools.contains(.extrude))
        XCTAssertTrue(closedTools.contains(.revolve))
        XCTAssertTrue(closedTools.contains(.sweep))
        XCTAssertTrue(closedTools.contains(.loft))
        XCTAssertTrue(closedTools.contains(.planeOnCurve))
        XCTAssertFalse(closedTools.contains(.axisAlongEdge))

        vm.selectedSketchEntityIDs = [lineID]
        let lineTools = SelectionToolRules.tools(for: vm.selectionToolContext)
        XCTAssertFalse(lineTools.contains(.extrude))
        XCTAssertTrue(lineTools.contains(.axisAlongEdge))
        XCTAssertTrue(lineTools.contains(.planePerpToEdge))
        XCTAssertTrue(lineTools.contains(.planeThroughEdgeAtAngle))
        XCTAssertTrue(lineTools.contains(.planeOnCurve))

        let lineSeed = vm.readConstructionSeed()
        XCTAssertNotNil(lineSeed.edge)
        XCTAssertNotNil(lineSeed.curve)

        vm.selectedSketchEntityIDs = [arcID]
        let arcTools = SelectionToolRules.tools(for: vm.selectionToolContext)
        XCTAssertFalse(arcTools.contains(.axisAlongEdge))
        XCTAssertTrue(arcTools.contains(.planeOnCurve))

        let arcSeed = vm.readConstructionSeed()
        XCTAssertNil(arcSeed.edge)
        XCTAssertNotNil(arcSeed.curve)
    }

    func testExtendingPlaneAndBodyExecutesSplitAndMirrorImmediately() throws {
        let vm = try makeViewModel()
        let body = addBox(vm, name: "Block", at: .zero) // y in 0...2
        let plane = ConstructionPlane(plane: .offsetGround(y: 1), size: 20)
        vm.session.perform(AddConstructionPlaneCommand(plane: plane))

        // Select body first via Shift-click/tap, then extend with the plane.
        vm.selection = [body.id]
        vm.updateModeForSelection()
        vm.tapShiftHeld = true
        vm.handle(.tap(ray: Ray(origin: SIMD3(5, 20, 0), direction: SIMD3(0, -1, 0))))
        vm.tapShiftHeld = false

        XCTAssertEqual(vm.selectedPlane?.id, plane.id)
        XCTAssertEqual(vm.selection, [body.id])
        XCTAssertEqual(vm.selectionCountText, "1 plane, 1 body")
        XCTAssertEqual(vm.selectionRailSubtitle, "1 plane, 1 body")

        let mixedTools = SelectionToolRules.tools(for: vm.selectionToolContext)
        XCTAssertTrue(mixedTools.contains(.split))
        XCTAssertTrue(mixedTools.contains(.mirror))

        // Mirror across the selected plane immediately.
        vm.mirrorKeepsOriginals = true
        vm.mirrorSelectionAcrossSelectedPlane()
        XCTAssertNil(vm.selectedPlaneID)
        XCTAssertEqual(vm.session.document.bodies.count, 2)

        // Undo mirror, re-select plane + body, and split immediately across it.
        vm.undo()
        XCTAssertEqual(vm.session.document.bodies.count, 1)
        vm.selection = [body.id]
        vm.updateModeForSelection()
        vm.selectedPlaneID = plane.id
        vm.beginSplitCutterPick()
        XCTAssertNil(vm.selectedPlaneID)
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertEqual(vm.session.document.bodies.count, 2)
    }

    func testCancelToolSelectionClearsSelectionsAndTransformTools() throws {
        let vm = try makeViewModel()
        let body = addBox(vm, name: "Block", at: .zero)
        let plane = ConstructionPlane(plane: .offsetGround(y: 5), size: 20)
        vm.session.perform(AddConstructionPlaneCommand(plane: plane))
        let lineID = UUID()
        let sketch = Sketch(name: "S", plane: .ground, entities: [
            .line(id: lineID, a: SIMD2(10, 0), b: SIMD2(14, 0)),
        ])
        vm.session.perform(AddSketchCommand(sketch: sketch))

        // Scale active on body + plane + sketch selection.
        vm.selection = [body.id]
        vm.updateModeForSelection()
        vm.selectedPlaneID = plane.id
        vm.selectedSketchEntityIDs = [lineID]
        vm.beginScaleTool()
        XCTAssertTrue(vm.scaleEntryActive)

        vm.cancelToolSelection()
        XCTAssertFalse(vm.scaleEntryActive)
        XCTAssertTrue(vm.selection.isEmpty)
        XCTAssertNil(vm.selectedPlaneID)
        XCTAssertTrue(vm.selectedSketchEntityIDs.isEmpty)
        XCTAssertEqual(vm.mode, .idle)

        // Translating mode cleared too.
        vm.selection = [body.id]
        vm.updateModeForSelection()
        vm.beginMoveTool()
        XCTAssertEqual(vm.mode, .translating)
        vm.cancelToolSelection()
        XCTAssertEqual(vm.mode, .idle)
        XCTAssertTrue(vm.selection.isEmpty)
    }

    func testSketchRotateKeepsShapeToolsAndTransformSwitchRestoresSelectedMode() throws {
        let vm = try makeViewModel()
        let lineID = UUID()
        let sketch = Sketch(name: "S", plane: .ground, entities: [
            .line(id: lineID, a: SIMD2(10, 0), b: SIMD2(20, 0)),
        ])
        vm.session.perform(AddSketchCommand(sketch: sketch))

        vm.selectedSketchEntityIDs = [lineID]
        vm.beginRotateTool()
        XCTAssertEqual(vm.mode, .rotatingAroundAxis)
        XCTAssertEqual(vm.selectionRailSubtitle, "1 shape")
        let rotateTools = SelectionToolRules.tools(for: vm.selectionToolContext)
        XCTAssertTrue(rotateTools.contains(.move))
        XCTAssertTrue(rotateTools.contains(.rotate))
        XCTAssertEqual(vm.selectionToolContext.activeTool, .rotate)

        // Switching off a body transform tool keeps the body selected in `.selected`.
        let body = addBox(vm, name: "Block", at: .zero)
        vm.cancelToolSelection()
        vm.selection = [body.id]
        vm.updateModeForSelection()
        vm.beginMoveTool()
        XCTAssertEqual(vm.mode, .translating)
        vm.cancelActiveTransformToolWithoutDeselecting()
        XCTAssertEqual(vm.selection, [body.id])
        XCTAssertEqual(vm.mode, .selected(body.id))
    }
}
