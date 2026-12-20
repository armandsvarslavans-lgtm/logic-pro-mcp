import Foundation
import XCTest
@testable import LogicProMCP

final class MCUAutomationTests: XCTestCase {
    func testFaderScaleFollowsTheMeasuredLevels() {
        XCTAssertEqual((MCUFaderScale.travel(db: 0) * 16383).rounded(), 12443)
        XCTAssertEqual((MCUFaderScale.travel(db: 6) * 16383).rounded(), 14845)
        XCTAssertEqual((MCUFaderScale.travel(db: 9) * 16383).rounded(), 14845, "Logic's fader stops at +6 dB")
        XCTAssertEqual(MCUFaderScale.travel(db: -200), 0)
        XCTAssertEqual(MCUFaderScale.db(travel: 0), -.infinity)
        XCTAssertEqual(MCUFaderScale.db(travel: 1), 6)
        for db in stride(from: -60.0, through: 6, by: 0.5) {
            XCTAssertTrue(abs(MCUFaderScale.db(travel: MCUFaderScale.travel(db: db)) - db) < 1e-9, "\(db)")
        }
        for (a, b) in zip(MCUFaderScale.points, MCUFaderScale.points.dropFirst()) {
            XCTAssertTrue(a.position < b.position && a.db < b.db, "the scale must rise at \(b)")
        }
    }

    /// Digits as Logic 13 sent them.
    func testTimecodeInBars() throws {
        let four = try XCTUnwrap(MCUMeter("4/4"))
        XCTAssertEqual(four.bars(timecode: " 17 1 1  1"), 17)
        XCTAssertEqual(four.bars(timecode: " 19 3 1  1"), 19.5)
        XCTAssertEqual(four.bars(timecode: " 20 1 1 31"), 20 + 30.0 / 3840)
        XCTAssertEqual(four.bars(timecode: "  1. 1. 1.  1"), 1, "dots of the digits are ignored")
        XCTAssertNil(four.bars(timecode: "          "))
        XCTAssertNil(four.bars(timecode: " 17 1 1"))
        XCTAssertEqual(four.barSeconds(tempo: 150), 1.6)
        let six = try XCTUnwrap(MCUMeter("6/8"))
        XCTAssertEqual(six.bars(timecode: "  2 4 1  1"), 2.5)
        XCTAssertEqual(six.barSeconds(tempo: 120), 1.5)
        XCTAssertNil(MCUMeter("4"))
        XCTAssertNil(MCUMeter("4/5"))
    }

    func testCurve() throws {
        let curve = try XCTUnwrap(MCUAutomationCurve([.init(bar: 9, travel: 0.2), .init(bar: 11, travel: 0.6), .init(bar: 11.5, travel: 0)]))
        XCTAssertEqual(curve.travel(at: 5), 0.2)
        XCTAssertTrue(abs(curve.travel(at: 10) - 0.4) < 1e-9)
        XCTAssertTrue(abs(curve.travel(at: 11.25) - 0.3) < 1e-9)
        XCTAssertEqual(curve.travel(at: 40), 0)
        XCTAssertEqual(curve.checks(), [9, 10, 11, 11.5])
        XCTAssertEqual(MCUAutomationCurve(text: curve.text), curve)
        XCTAssertNil(MCUAutomationCurve([]))
        XCTAssertNil(MCUAutomationCurve([.init(bar: 9, travel: 0), .init(bar: 9, travel: 1)]), "two points on one spot")
        XCTAssertNil(MCUAutomationCurve(text: "9:0.2;x"))
    }

    func testChecksStayFewOnLongMoves() throws {
        let long = try XCTUnwrap(MCUAutomationCurve([.init(bar: 1, travel: 0), .init(bar: 101, travel: 1)]))
        XCTAssertTrue(long.checks().count <= 16)
        XCTAssertEqual(long.checks().first, 1)
        XCTAssertEqual(long.checks().last, 101)
    }

    func testSelectionDetour() {
        XCTAssertEqual(MCU.selectionDetour(to: 7, selected: []), 6)
        XCTAssertEqual(MCU.selectionDetour(to: 0, selected: [0]), 1)
        XCTAssertEqual(MCU.selectionDetour(to: 3, selected: [2]), 4, "a strip already selected changes nothing")
        XCTAssertEqual(MCU.selectionDetour(to: 3, selected: [2, 4]), 1)
        XCTAssertNil(MCU.selectionDetour(to: 3, selected: Set(0..<8)))
    }

    func testMissingAutomation() throws {
        let curve = try XCTUnwrap(MCUAutomationCurve([.init(bar: 5, travel: 0.3), .init(bar: 7, travel: 0.5)]))
        XCTAssertTrue(curve.missing(in: [0.5, 0.5, 0.5]))
        XCTAssertFalse(curve.missing(in: [0.3, 0.4, 0.5]))
        XCTAssertFalse(curve.missing(in: [0.3, 0.4, 0.4]), "a curve that is there but off is not missing")
        let level = try XCTUnwrap(MCUAutomationCurve([.init(bar: 5, travel: 0.4), .init(bar: 7, travel: 0.4)]))
        XCTAssertFalse(level.missing(in: [0.7, 0.7, 0.7]), "a level curve cannot be told from none")
    }
}
