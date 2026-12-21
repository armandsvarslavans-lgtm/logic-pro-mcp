import XCTest
@testable import LogicProMCP

final class MCUProtocolTests: XCTestCase {
    func testHandshakeAnswersLogicsQueryAndConfirmsItsReply() {
        var state = MCUSurfaceState()
        let query = state.apply([0xF0, 0x00, 0x00, 0x66, 0x14, 0x00, 0xF7])
        XCTAssertEqual(query, MCU.hostConnectionQuery(model: 0x14))
        XCTAssertFalse(state.connected)
        let reply = [0xF0, 0x00, 0x00, 0x66, 0x14, 0x02] + MCU.serial + [0, 0, 0, 0, 0xF7]
        XCTAssertEqual(state.apply(reply), MCU.connectionConfirmation(model: 0x14))
        XCTAssertTrue(state.connected)
    }

    func testDisplayWritesLandAtTheirOffset() {
        var state = MCUSurfaceState()
        _ = state.apply([0xF0, 0x00, 0x00, 0x66, 0x14, 0x12, 0x00] + Array("Kick In".utf8) + [0xF7])
        _ = state.apply([0xF0, 0x00, 0x00, 0x66, 0x14, 0x12, 56 + 7] + Array("  -64 ".utf8) + [0xF7])
        XCTAssertEqual(state.cell(row: 0, strip: 0), "Kick In")
        XCTAssertEqual(state.cell(row: 1, strip: 1), "-64")
        XCTAssertEqual(state.lcdRevision, 2)
        XCTAssertTrue(state.connected)
    }

    func testLEDsFadersAndRings() {
        var state = MCUSurfaceState()
        _ = state.apply([0x90, 0x02, 0x7F])
        _ = state.apply([0xE1, 0x7F, 0x7F])
        _ = state.apply([0xB0, 0x33, 0x46])
        XCTAssertTrue(state.isLit(MCU.StripButton.rec.note(strip: 2)))
        XCTAssertEqual(state.fader(1), 1, accuracy: 0.0001)
        XCTAssertEqual(MCU.ring(state.rings[3]), MCU.Ring(position: 6, mode: 0, center: true))
        _ = state.apply([0x90, 0x02, 0x00])
        XCTAssertFalse(state.isLit(0x02), "switched off once is off")
        _ = state.apply([0x90, 0x02, 0x7F])
        _ = state.apply([0x90, 0x02, 0x00])
        XCTAssertTrue(state.isLit(0x02), "on, off, on, off: Logic is blinking it")
        XCTAssertFalse(state.isLit(0x02, now: .now + .seconds(2)))
    }

    func testParserJoinsSysExSplitAcrossPacketsAndKeepsRunningStatus() {
        var parser = MIDIByteParser()
        XCTAssertEqual(parser.feed([0xF0, 0x00, 0x00, 0x66]), [])
        XCTAssertEqual(parser.feed([0x14, 0x00, 0xF7, 0x90, 0x01, 0x7F, 0x02, 0x00]), [
            [0xF0, 0x00, 0x00, 0x66, 0x14, 0x00, 0xF7], [0x90, 0x01, 0x7F], [0x90, 0x02, 0x00],
        ])
        XCTAssertEqual(parser.feed([0xD0, 0x15, 0xF8, 0x23]), [[0xD0, 0x15], [0xD0, 0x23]])
    }

    func testOutgoingMessages() {
        XCTAssertEqual(MCU.vpot(strip: 2, ticks: 5), [0xB0, 0x12, 0x05])
        XCTAssertEqual(MCU.vpot(strip: 0, ticks: -3), [0xB0, 0x10, 0x43])
        XCTAssertEqual(MCU.fader(strip: 0, value: 1), [0xE0, 0x7F, 0x7F])
        XCTAssertEqual(MCU.fader(strip: 8, value: 0), [0xE8, 0x00, 0x00])
        XCTAssertEqual(MCU.name(ofNote: 0x1A), "select_3")
        XCTAssertEqual(MCU.name(ofNote: 0x2B), "plugin")
    }

    func testDisplayNumbers() {
        XCTAssertEqual(MCU.number(in: " -64 "), -64)
        XCTAssertEqual(MCU.number(in: "+12"), 12)
        XCTAssertEqual(MCU.number(in: "-3,5dB"), -3.5)
        XCTAssertEqual(MCU.number(in: "1.20k"), 1200)
        XCTAssertEqual(MCU.number(in: "C"), 0)
        XCTAssertNil(MCU.number(in: "Off"))
    }

    func testBankOffsetFromAbbreviatedNames() {
        let tracks = ["Kick In", "Kick Out", "Snare Top", "Snare Bottom", "Hi-Hat", "Tom 1", "Tom 2",
                      "Floor Tom", "OH L", "OH R"]
        XCTAssertEqual(MCU.bankOffset(
            stripNames: ["Kick In", "KickOut", "SnrTop", "SnrBttm", "Hi-Hat", "Tom 1", "Tom 2", "FlrTom"],
            trackNames: tracks
        ), 0)
        XCTAssertEqual(MCU.bankOffset(
            stripNames: ["SnrTop", "SnrBttm", "Hi-Hat", "Tom 1", "Tom 2", "FlrTom", "OH L", "OH R"],
            trackNames: tracks
        ), 2)
        XCTAssertEqual(MCU.bankOffset(
            stripNames: ["OH L", "OH R", "", "", "", "", "", ""],
            trackNames: tracks
        ), 8)
        XCTAssertNil(MCU.bankOffset(stripNames: Array(repeating: "", count: 8), trackNames: tracks))
        XCTAssertFalse(MCU.abbreviates("Tom 2", "Tom 1"))
        let covered = ["SnrTop", "SnrBot", "Hi-Hat", "Tom 1", "Tom 2", "FloTom", "OH L", "Pan"]
        XCTAssertNil(MCU.bankOffset(stripNames: covered, trackNames: tracks))
        XCTAssertEqual(MCU.bankOffset(stripNames: covered, trackNames: tracks, allowing: 1), 2)
        let lastBank = ["Hi-Hat", "Tom 1", "Tom 2", "FloTom", "OH L", "OH R", "St Out", "Master"]
        XCTAssertEqual(MCU.bankOffset(stripNames: lastBank, trackNames: tracks), 4)
    }

    func testParameterNamesMatchLogicsShortForms() {
        // The Compressor's first page as Logic 13 shows it on the surface.
        let page = ["CirTyp", "Thrs", "Ratio", "Attack", "Rel", "AutRel", "MakeUp", "AutGai"]
        XCTAssertEqual(MCU.matchName("Threshold", among: page), .found(1))
        XCTAssertEqual(MCU.matchName("Thrs", among: page), .found(1))
        XCTAssertEqual(MCU.matchName("Circuit Type", among: page), .found(0))
        XCTAssertEqual(MCU.matchName("Release", among: page), .found(4))
        XCTAssertEqual(MCU.matchName("Auto Release", among: page), .found(5))
        XCTAssertEqual(MCU.matchName("Auto Gain", among: page), .found(7))
        XCTAssertEqual(MCU.matchName("Make Up", among: page), .found(6))
        XCTAssertEqual(MCU.matchName("ratio", among: page), .found(2))
        XCTAssertEqual(MCU.matchName("Knee", among: page), .none)
        // An exact name wins over a short form that would also fit.
        XCTAssertEqual(MCU.matchName("Rel", among: ["Rel", "Relatv"]), .found(0))
        // Two short forms that both fit: refuse rather than guess.
        XCTAssertEqual(MCU.matchName("Release Time", among: ["Rel", "RelTim"]), .ambiguous(["Rel", "RelTim"]))
        // The first letter must match.
        XCTAssertEqual(MCU.matchName("Gain", among: ["AutGai"]), .none)
        // A cut-off name still counts as the same name.
        XCTAssertEqual(MCU.matchName("Threshold", among: ["Thresho", "Ratio"]), .found(0))
    }

    func testPluginNamesAndBrowsedText() {
        XCTAssertTrue(MCU.sameName("Compressor (m/s)", "compressor"))
        XCTAssertTrue(MCU.sameName("Parametric EQ (m/m)", "Parametric EQ"))
        XCTAssertFalse(MCU.sameName("Multipressor", "Compressor"))
        XCTAssertTrue(MCU.sameName("Thresho", "Threshold"))
        XCTAssertEqual(
            MCU.changedText(
                from: "ParEQ  --     --     --     --     --     --     --     ",
                to: "ParEQ  Parametric EQ (m/m)  --     --     --     --     "
            ),
            "Parametric EQ (m/m)"
        )
        XCTAssertNil(MCU.changedText(from: "same", to: "same"))
    }

    func testParameterNamesRunAcrossCells() {
        var state = MCUSurfaceState()
        let top = "Gain          Frequency     Q-Factor      -             "
        _ = state.apply([0xF0, 0x00, 0x00, 0x66, 0x14, 0x12, 0x00] + Array(top.utf8) + [0xF7])
        XCTAssertEqual(state.span(row: 0, from: 2, cells: 2), "Frequency")
        XCTAssertEqual(state.span(row: 0, from: 4, cells: 4), "Q-Factor")
        XCTAssertEqual(state.span(row: 0, from: 0, cells: 2), "Gain")
    }

    func testTimecodeAndAssignmentDigits() {
        var state = MCUSurfaceState()
        _ = state.apply([0xB0, 0x4B, 0x10])  // "P"
        _ = state.apply([0xB0, 0x4A, 0x0E])  // "N"
        XCTAssertEqual(state.assignment, "PN")
        _ = state.apply([0xB0, 0x40, 0x31])  // rightmost digit "1"
        XCTAssertTrue(state.timecode.hasSuffix("1"))
    }

    /// The name starts at the slot's own cell; the first slot's label stays in front of it.
    func testBrowsedPluginInSecondSlot() {
        let old = "Cha EQ --     --     --     --     --     --     --     "
        let new = "Cha EQ Compressor (s/s)     --     --     --     --     "
        let shown = MCU.browsedPlugin(from: old, to: new, strip: 1)
        XCTAssertEqual(shown, .init(name: "Compressor", format: "s/s"))
        XCTAssertEqual(shown?.matches("Compressor"), true)
        XCTAssertEqual(shown?.matches("Channel EQ"), false)
        XCTAssertNil(MCU.browsedPlugin(from: old, to: old, strip: 1))
    }

    func testBrowsedPluginMatches() {
        func shown(_ text: String) -> MCU.BrowsedPlugin { .parse(text) }
        XCTAssertFalse(shown("Ozone 11 (s/s)").matches("Ozone 11 Exciter"))
        XCTAssertTrue(shown("Ozone 11 Excit").matches("Ozone 11 Exciter"), "cut off at the end of the row")
        XCTAssertFalse(shown("RCompressor (m) (s/s)").matches("RCompressor"))
        XCTAssertTrue(shown("RCompressor (s) (s/s)").matches("RCompressor"))
        XCTAssertFalse(shown("--").matches("Compressor"))
    }

    func testPageNotice() {
        let page = MCU.page(in: "Page 2/6                                                ")
        XCTAssertEqual(page?.page, 2)
        XCTAssertEqual(page?.pages, 6)
        XCTAssertNil(MCU.page(in: "Gain   Freq   Q      "))
        XCTAssertTrue(MCU.hasNotice("Insert 1 \"Channel EQ (s/s)\"                            "))
        XCTAssertFalse(MCU.hasNotice("LoCutF LoCutS LoShGa "))
    }
}
