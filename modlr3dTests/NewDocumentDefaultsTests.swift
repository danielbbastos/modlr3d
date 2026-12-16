import XCTest
@testable import modlr3d

/// A design created from the gallery starts with the grid locked at 1 mm;
/// a reopened one does not.
final class NewDocumentDefaultsTests: XCTestCase {
    func testAMarkIsTakenOnce() {
        var marks = FreshDocumentMarks<String>()
        marks.mark("new")
        XCTAssertTrue(marks.take("new"))
        // Reopening the same design: no longer new.
        XCTAssertFalse(marks.take("new"))
    }

    func testUnmarkedDesignsAreNotNew() {
        var marks = FreshDocumentMarks<String>()
        marks.mark("a")
        XCTAssertFalse(marks.take("b"))
        XCTAssertTrue(marks.take("a"))
    }

    @MainActor
    func testTheDefaultGridIsOneMillimetre() {
        XCTAssertEqual(NewDocumentDefaults.lockedGridSpacingMM, 1)
    }
}
