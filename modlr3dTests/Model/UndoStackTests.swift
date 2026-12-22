import XCTest
@testable import modlr3d

@MainActor
final class UndoStackTests: XCTestCase {

    func testAmendLastCoalescesWhenRedoHistoryIsEmpty() {
        let stack = UndoStack()
        var doc = DesignDocument()
        let v0 = Variable(name: "w", expression: "10", value: 10)
        let v1 = Variable(id: v0.id, name: "w", expression: "20", value: 20)
        let v2 = Variable(id: v0.id, name: "w", expression: "30", value: 30)

        stack.perform(AddVariableCommand(variable: v0), on: &doc)
        stack.perform(EditVariableCommand(before: v0, after: v1), on: &doc)
        stack.amendLast(EditVariableCommand(before: v0, after: v2), on: &doc)

        XCTAssertEqual(stack.undoCommands.count, 2)
        XCTAssertTrue(stack.redoCommands.isEmpty)
        XCTAssertEqual(doc.variables.first?.value, 30)

        stack.undo(on: &doc)
        XCTAssertEqual(doc.variables.first?.value, 10)
    }

    func testAmendLastWhenRedoIsNonEmptyPushesNewStepAndClearsRedo() {
        let stack = UndoStack()
        var doc = DesignDocument()
        let v0 = Variable(name: "w", expression: "10", value: 10)
        let v1 = Variable(id: v0.id, name: "w", expression: "20", value: 20)
        let v2 = Variable(id: v0.id, name: "w", expression: "35", value: 35)

        stack.perform(AddVariableCommand(variable: v0), on: &doc)
        stack.perform(EditVariableCommand(before: v0, after: v1), on: &doc)
        stack.undo(on: &doc)

        XCTAssertEqual(stack.undoCommands.count, 1)
        XCTAssertEqual(stack.redoCommands.count, 1)
        XCTAssertEqual(doc.variables.first?.value, 10)

        // Amending with non-empty redo history must push a new step rather than
        // overwriting the preserved AddVariableCommand, and must clear redo.
        stack.amendLast(EditVariableCommand(before: v0, after: v2), on: &doc)

        XCTAssertEqual(stack.undoCommands.count, 2)
        XCTAssertTrue(stack.redoCommands.isEmpty)
        XCTAssertEqual(doc.variables.first?.value, 35)

        stack.undo(on: &doc)
        XCTAssertEqual(doc.variables.first?.value, 10)

        stack.undo(on: &doc)
        XCTAssertTrue(doc.variables.isEmpty)
    }

    func testRollBackLastUndoesWithoutARedo() {
        let stack = UndoStack()
        var doc = DesignDocument()
        let v0 = Variable(name: "w", expression: "10", value: 10)
        stack.perform(AddVariableCommand(variable: v0), on: &doc)
        stack.perform(EditVariableCommand(before: v0, after: Variable(id: v0.id, name: "w", expression: "20", value: 20)),
                      on: &doc)
        stack.rollBackLast(on: &doc)
        XCTAssertEqual(doc.variables.first?.value, 10)
        XCTAssertEqual(stack.undoCommands.count, 1)
        XCTAssertFalse(stack.canRedo)
    }

    func testAmendLastOnEmptyUndoStackPushesNewStep() {
        let stack = UndoStack()
        var doc = DesignDocument()
        let v0 = Variable(name: "w", expression: "10", value: 10)

        stack.amendLast(AddVariableCommand(variable: v0), on: &doc)

        XCTAssertEqual(stack.undoCommands.count, 1)
        XCTAssertTrue(stack.redoCommands.isEmpty)
        XCTAssertEqual(doc.variables.first?.value, 10)
    }
}
