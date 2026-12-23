//
//  ExpressionValueFieldTests.swift
//  modlr3dTests
//
//  What a value field's text makes of the value behind it.
//

import XCTest
@testable import modlr3d

final class ExpressionValueFieldTests: XCTestCase {

    private func value(_ text: String, _ current: Double, edited: Bool = true,
                       kind: ExpressionValueField.Kind = .plain,
                       clamp: ClosedRange<Double>? = nil) -> Double? {
        ExpressionValueField.value(from: text, edited: edited, current: current, kind: kind,
                                   unit: .millimeters, clamp: clamp)
    }

    /// The field shows three decimals; confirming it untouched must not
    /// round the value.
    func testUntouchedTextKeepsTheExactValue() {
        let turns = 100.0 / 360
        XCTAssertEqual(ExpressionValueField.display(turns, kind: .plain, unit: .millimeters), "0.278")
        XCTAssertEqual(value("0.278", turns, edited: false), turns)
        let pitch = 10.0 / 3
        XCTAssertEqual(value("3.333", pitch, edited: false, kind: .length), pitch)
    }

    /// Typing the number already shown means exactly that number.
    func testRetypingTheShownNumberRoundsTheValue() {
        XCTAssertEqual(ExpressionValueField.display(5.0003, kind: .length, unit: .millimeters), "5")
        XCTAssertEqual(value("5", 5.0003, kind: .length), 5)
    }

    func testTypedTextIsAppliedAndClamped() {
        XCTAssertEqual(value("0.28", 100.0 / 360), 0.28)
        XCTAssertEqual(value("25.4/2", 1, kind: .length), 12.7)
        XCTAssertEqual(value("500", 1, clamp: 0...100), 100)
        XCTAssertNil(value("abc(", 1))
    }
}
