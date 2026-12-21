import XCTest

@testable import LogicProMCP

/// Help texts as Logic 13.0.1 gives them.
final class RegionMapTests: XCTestCase {
    private func region(_ name: String, _ from: Int, _ to: Int, kind: String = "audio", selected: Bool = false) -> RegionMap.Region {
        .init(name: name, start: .init(bar: from), end: .init(bar: to), kind: kind, selected: selected)
    }

    func testPositions() {
        XCTAssertEqual(SongPosition("105")?.full, "105.1.1.1")
        XCTAssertEqual(SongPosition("105.3")?.text, "105.3")
        XCTAssertEqual(SongPosition("47.1.3.236")?.text, "47.1.3.236")
        XCTAssertNil(SongPosition("0"))
        XCTAssertNil(SongPosition("105."))
        XCTAssertNil(SongPosition("verse"))
        XCTAssertEqual(SongPosition(spoken: "66 bars 2 beats 4 divisions 151 ticks")?.full, "66.2.4.151")
        XCTAssertEqual(SongPosition(spoken: "1 bar")?.full, "1.1.1.1")
        XCTAssertTrue(SongPosition("105.3")! < SongPosition("106")!)
    }

    func testRegionFromHelpText() {
        let audio = RegionMap.region(
            name: "Clap.9", help: "Region starts at 47 bars 2 beats  and ends at 51 bars , Audio region. An editable object", selected: true)
        XCTAssertEqual(audio?.start.text, "47.2")
        XCTAssertEqual(audio?.end.text, "51")
        XCTAssertEqual(audio?.kind, "audio")
        XCTAssertEqual(audio?.muted, false)
        // Chords stand between the end and the kind of a MIDI region.
        let midi = RegionMap.region(
            name: "Keys, muted", help: "Region starts at 47 bars  and ends at 55 bars , b flat minor 47 bars , a flat major 49 bars , MIDI region. Contains", selected: false)
        XCTAssertEqual(midi?.end.text, "55")
        XCTAssertEqual(midi?.kind, "midi")
        XCTAssertEqual(midi?.name, "Keys")
        XCTAssertEqual(midi?.muted, true)
        let folder = RegionMap.region(name: "muted", help: "Region starts at 3 bars  and ends at 279593 bars 2 beats 64 ticks , Folder region. A container", selected: false)
        XCTAssertEqual(folder?.kind, "folder")
        XCTAssertEqual(folder?.name, "")
        XCTAssertNil(RegionMap.region(name: "x", help: "Something else", selected: false))
    }

    func testTargets() {
        let map = RegionMap(tracks: [
            .init(index: 0, name: "Stems", regions: [region("", 1, 200, kind: "folder")]),
            .init(index: 1, name: "Clap", regions: [region("Clap.1", 47, 51), region("Clap.2", 51, 55, selected: true)]),
        ])
        func items(_ target: RegionMap.Target) -> Set<RegionMap.Pick> { map.picks(for: target) }
        XCTAssertEqual(items(.init(tracks: [1], which: .at([.init(bar: 50)]))), [.init(track: 1, item: 0)])
        XCTAssertEqual(items(.init(tracks: [1], which: .at([.init(bar: 51)]))), [.init(track: 1, item: 1)], "the end is not inside")
        XCTAssertEqual(items(.init(tracks: [1], which: .span(.init(bar: 47), .init(bar: 51)))), [.init(track: 1, item: 0)])
        XCTAssertEqual(items(.init(tracks: [1], which: .name("clap.2"))), [.init(track: 1, item: 1)])
        XCTAssertEqual(items(.init(tracks: [0, 1], which: .all)).count, 3)
        XCTAssertEqual(items(.init(tracks: [0, 1], skipFolders: true, which: .all)).count, 2)
        XCTAssertEqual(map.selected, [.init(track: 1, item: 1)])
    }

    func testChanges() {
        let before = RegionMap(tracks: [.init(index: 0, name: "Inst", regions: [region("A", 1, 5)]), .init(index: 1, name: "Clap", regions: [region("B", 1, 9)])])
        var selectedOnly = before
        selectedOnly.tracks[0].regions[0].selected = true
        XCTAssertTrue(before.changes(to: selectedOnly) == ([], []), "a selection is not a change")
        // A new track above moves the rows but changes no region there.
        let after = RegionMap(tracks: [
            .init(index: 0, name: "Inst", regions: [region("A", 1, 5)]),
            .init(index: 1, name: "Bounce", regions: [region("New", 1, 5)]),
            .init(index: 2, name: "Clap", regions: [region("B", 1, 5), region("B.1", 5, 9)]),
        ])
        let changes = before.changes(to: after)
        XCTAssertEqual(changes.removed.map(\.name), ["B"])
        XCTAssertEqual(changes.added.map(\.name), ["New", "B", "B.1"])
        XCTAssertEqual(changes.added.map(\.track), [1, 2, 2])
    }

    func testTrackRowsWithAndWithoutMute() {
        XCTAssertEqual(ArrangeSnapshot.lane(fromDescription: "Track 2 “Hats”")?.name, "Hats")
        XCTAssertEqual(ArrangeSnapshot.lane(fromDescription: "Track 2 “Hats”, mute")?.name, "Hats")
        XCTAssertEqual(ArrangeSnapshot.lane(fromDescription: "Track 2 “Hats”, mute")?.index, 1)
    }

    func testQuantizeNames() {
        let menu = ["Off", "1/1 Note", "1/16 Note", "1/8 Triplet (1/12)", "1/16 Triplet (1/24)", "1/16 Swing C", "7-Tuplet"]
        XCTAssertEqual(QuantizeValue.item("1/16", in: menu), "1/16 Note")
        XCTAssertEqual(QuantizeValue.item("1/8T", in: menu), "1/8 Triplet (1/12)")
        XCTAssertEqual(QuantizeValue.item("1/16 triplet", in: menu), "1/16 Triplet (1/24)")
        XCTAssertEqual(QuantizeValue.item("1/16 swing c", in: menu), "1/16 Swing C")
        XCTAssertEqual(QuantizeValue.item("off", in: menu), "Off")
        XCTAssertNil(QuantizeValue.item("1/7", in: menu))
    }
}
