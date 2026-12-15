import XCTest
@testable import LogicProMCP

final class StripIOTests: XCTestCase {
    private func candidate(_ text: String?, y: CGFloat, description: String? = nil) -> StripIO.Candidate {
        StripIO.Candidate(y: y, description: description, text: text)
    }

    func testInputTargetsAreNamedTheWayLogicShowsThem() {
        XCTAssertEqual(StripIO.inputTarget("4"), "Input 4")
        XCTAssertEqual(StripIO.inputTarget("1-2"), "Input 1-2")
        XCTAssertEqual(StripIO.inputTarget("none"), "No Input")
        XCTAssertEqual(StripIO.inputTarget("No Input"), "No Input")
        XCTAssertEqual(StripIO.inputTarget("Input 7"), "Input 7")
    }

    func testNarrowStripsShortenInputToIn() {
        XCTAssertTrue(StripIO.matches(slotText: "In 10", target: "Input 10"))
        XCTAssertTrue(StripIO.matches(slotText: "Input 10", target: "Input 10"))
        XCTAssertFalse(StripIO.matches(slotText: "Input 1", target: "Input 10"))
        XCTAssertFalse(StripIO.matches(slotText: "Input 12", target: "Input 1-2"))
        XCTAssertTrue(StripIO.matches(slotText: "Input 1-2", target: "Input 1-2"))
        XCTAssertFalse(StripIO.matches(slotText: nil, target: "Input 1"))
    }

    func testClassifiesObviousSlots() {
        XCTAssertEqual(StripIO.classify(candidate("Input 3", y: 0)), .input)
        XCTAssertEqual(StripIO.classify(candidate("In 10", y: 0)), .input)
        XCTAssertEqual(StripIO.classify(candidate("No Input", y: 0)), .input)
        XCTAssertEqual(StripIO.classify(candidate("Stereo Out", y: 0)), .output)
        XCTAssertEqual(StripIO.classify(candidate("Out 3-4", y: 0)), .output)
        XCTAssertEqual(StripIO.classify(candidate("x", y: 0, description: "Output")), .output)
        XCTAssertNil(StripIO.classify(candidate("Setting", y: 0)))
        XCTAssertNil(StripIO.classify(candidate("Group", y: 0)))
        XCTAssertNil(StripIO.classify(candidate("Read", y: 0)))
    }

    func testPicksTheRightButtonAndNeverAnUnrelatedOne() {
        let strip = [
            candidate("Setting", y: 10), candidate("Input 4", y: 60), candidate("Stereo Out", y: 120),
            candidate("Group", y: 140), candidate("Read", y: 160),
        ]
        XCTAssertEqual(StripIO.pick(.input, among: strip), 1)
        XCTAssertEqual(StripIO.pick(.output, among: strip), 2)
        XCTAssertNil(StripIO.pick(.input, among: [candidate("Setting", y: 10), candidate("Read", y: 160)]))
    }

    func testBusSitsInTheSlotItsNeighbourLeavesFree() {
        let busOut = [candidate("Input 1", y: 60), candidate("Bus 2", y: 120)]
        XCTAssertEqual(StripIO.pick(.output, among: busOut), 1)
        let busIn = [candidate("Bus 2", y: 60), candidate("Stereo Out", y: 120)]
        XCTAssertEqual(StripIO.pick(.input, among: busIn), 0)
        // A bus below a labelled output cannot be the input.
        let impossible = [candidate("Stereo Out", y: 60), candidate("Bus 2", y: 120)]
        XCTAssertNil(StripIO.pick(.input, among: impossible))
    }
}

final class StripIODescriptionTests: XCTestCase {
    func testLogic13StripButtonsAreFoundByTheirDescriptionText() {
        // Taken from a real ax_dump: the slot's choice is the button's description.
        let candidates = [
            StripIO.Candidate(y: 1008, description: "Stereo Out", text: "Stereo Out"),
            StripIO.Candidate(y: 981, description: "send button", text: "send button"),
            StripIO.Candidate(y: 902, description: "Input 1", text: "Input 1"),
            StripIO.Candidate(y: 819, description: "setting", text: "setting"),
        ]
        XCTAssertEqual(StripIO.pick(.input, among: candidates), 2)
        XCTAssertEqual(StripIO.pick(.output, among: candidates), 0)
    }
}
