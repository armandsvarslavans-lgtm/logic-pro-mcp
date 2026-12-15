import MCP
import XCTest
@testable import LogicProMCP

final class MIDIFileTests: XCTestCase {
    func testVariableLengthQuantities() {
        XCTAssertEqual(MIDIFile.vlq(0), [0x00])
        XCTAssertEqual(MIDIFile.vlq(0x7F), [0x7F])
        XCTAssertEqual(MIDIFile.vlq(0x80), [0x81, 0x00])
        XCTAssertEqual(MIDIFile.vlq(480), [0x83, 0x60])
        XCTAssertEqual(MIDIFile.vlq(0x0FFFFFFF), [0xFF, 0xFF, 0xFF, 0x7F])
    }

    func testNoteNamesUseLogicsMiddleCAsC3() {
        XCTAssertEqual(MIDIFile.pitch(named: "C3"), 60)
        XCTAssertEqual(MIDIFile.pitch(named: "A3"), 69)
        XCTAssertEqual(MIDIFile.pitch(named: "C-2"), 0)
        XCTAssertEqual(MIDIFile.pitch(named: "F#1"), 42)
        XCTAssertEqual(MIDIFile.pitch(named: "Bb2"), 58)
        XCTAssertEqual(MIDIFile.pitch(named: "b2"), 59)
        XCTAssertNil(MIDIFile.pitch(named: "H3"))
        XCTAssertNil(MIDIFile.pitch(named: "G9"))
    }

    func testEncodesHeaderConductorAndTrack() {
        let song = MIDIFileSong(tempo: 160, numerator: 6, denominator: 8, tracks: [
            MIDIFileTrack(name: "Bass", channel: 1, program: 33, notes: [MIDIFileNote(pitch: 36, start: 0, length: 1)]),
        ])
        let bytes = [UInt8](MIDIFile.encode(song))
        // MThd, length 6, format 1, 2 tracks, 480 ticks per quarter.
        XCTAssertEqual(Array(bytes[0..<14]), Array("MThd".utf8) + [0, 0, 0, 6, 0, 1, 0, 2, 0x01, 0xE0])
        // Conductor: 375000 us per quarter (160 BPM), 6/8.
        let conductorBody: [UInt8] = [0x00, 0xFF, 0x51, 0x03, 0x05, 0xB8, 0xD8,
                                      0x00, 0xFF, 0x58, 0x04, 6, 3, 24, 8,
                                      0x00, 0xFF, 0x2F, 0x00]
        XCTAssertEqual(Array(bytes[14..<22]), Array("MTrk".utf8) + [0, 0, 0, UInt8(conductorBody.count)])
        XCTAssertEqual(Array(bytes[22..<(22 + conductorBody.count)]), conductorBody)
        let trackBody: [UInt8] = [0x00, 0xFF, 0x03, 0x04] + Array("Bass".utf8)
            + [0x00, 0xC1, 33, 0x00, 0x91, 36, 100, 0x83, 0x60, 0x81, 36, 0, 0x00, 0xFF, 0x2F, 0x00]
        let start = 22 + conductorBody.count
        XCTAssertEqual(Array(bytes[start..<(start + 8)]), Array("MTrk".utf8) + [0, 0, 0, UInt8(trackBody.count)])
        XCTAssertEqual(Array(bytes[(start + 8)...]), trackBody)
    }

    func testRepeatedNoteEndsBeforeTheNextStarts() {
        let track = MIDIFileTrack(name: "K", channel: 9, program: nil, notes: [
            MIDIFileNote(pitch: 36, start: 1, length: 1),
            MIDIFileNote(pitch: 36, start: 0, length: 1),
        ])
        let notes = MIDIFile.events(of: track).dropFirst().map { [$0.tick] + $0.data.map(Int.init) }
        XCTAssertEqual(notes, [[0, 0x99, 36, 100], [480, 0x89, 36, 0], [480, 0x99, 36, 100], [960, 0x89, 36, 0]])
    }

    func testVeryShortNoteStillLastsOneTick() {
        let track = MIDIFileTrack(name: "K", channel: 0, program: nil, notes: [MIDIFileNote(pitch: 60, start: 0, length: 0.0001)])
        XCTAssertEqual(MIDIFile.events(of: track).map(\.tick), [0, 0, 1])
    }

    func testParsesTracksWithChannelsAndNoteForms() {
        let params: [String: Value] = [
            "tempo": .int(92),
            "time_signature": .string("3/4"),
            "tracks": .array([
                .object(["name": .string("Keys"), "program": .int(0), "notes": .array([
                    .array([.string("C3"), .int(0), .double(1.5)]),
                    .object(["pitch": .int(64), "start": .double(0.5), "length": .int(1), "velocity": .int(80)]),
                ])]),
                .object(["name": .string("Drums"), "drums": .bool(true), "notes": .array([
                    .array([.int(36), .int(0), .double(0.25), .int(120)]),
                ])]),
                .object(["notes": .array([.array([.int(40), .int(0), .int(1)])])]),
            ]),
        ]
        guard case .success(let song) = MIDIFile.song(from: params) else { return XCTFail("did not parse") }
        XCTAssertEqual(song.tempo, 92)
        XCTAssertEqual(song.numerator, 3)
        XCTAssertEqual(song.tracks.map(\.name), ["Keys", "Drums", "Track 3"])
        XCTAssertEqual(song.tracks.map(\.channel), [0, 9, 1])
        XCTAssertEqual(song.tracks[0].notes, [
            MIDIFileNote(pitch: 60, start: 0, length: 1.5),
            MIDIFileNote(pitch: 64, start: 0.5, length: 1, velocity: 80),
        ])
    }

    func testRejectsBadInput() {
        func failure(_ params: [String: Value]) -> String? {
            if case .failure(let message) = MIDIFile.song(from: params) { return message }
            return nil
        }
        XCTAssertNotNil(failure([:]))
        XCTAssertNotNil(failure(["tempo": .int(5), "tracks": .array([])]))
        XCTAssertNotNil(failure(["tracks": .array([.object(["name": .string("Empty"), "notes": .array([])])])]))
        let badNote = failure(["tracks": .array([.object(["notes": .array([.array([.int(200), .int(0), .int(1)])])])])])
        XCTAssertEqual(badNote?.hasPrefix("tracks[0].notes[0]"), true)
        XCTAssertNotNil(failure(["time_signature": .string("4/5"), "tracks": .array([.object(["notes": .array([.array([.int(60), .int(0), .int(1)])])])])]))
    }
}
