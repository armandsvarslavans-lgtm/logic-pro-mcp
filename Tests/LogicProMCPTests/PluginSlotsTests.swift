import CoreGraphics
import XCTest
@testable import LogicProMCP

final class PluginSlotsTests: XCTestCase {
    typealias E = PluginSlots.Element

    /// Logic 13's "Inst 1" strip with Splice Bridge and nothing inserted: setting, EQ, MIDI slot,
    /// instrument, one empty insert, sends.
    let fresh = PluginSlots.Layout([
        E(kind: .other, y: 797), E(kind: .other, y: 838), E(kind: .midiSlot, y: 874),
        E(kind: .slot(plugin: "Splice Bri"), y: 902), E(kind: .slot(plugin: nil), y: 930), E(kind: .other, y: 981),
    ])

    /// The same strip later, as read (elements come bottom first): next free slot, Pro-Q 4, an emptied
    /// slot 1, Serum 2, MIDI slot. (The 1-point "insert bars" are already left out, as `.other`.)
    let withGap = PluginSlots.Layout([
        E(kind: .slot(plugin: nil), y: 941), E(kind: .other, y: 920), E(kind: .slot(plugin: "Pro-Q 4"), y: 921),
        E(kind: .slot(plugin: nil), y: 899), E(kind: .slot(plugin: "Serum 2"), y: 871), E(kind: .midiSlot, y: 843),
    ])

    func testFindsTheInstrumentSlotBelowTheMIDISlot() {
        XCTAssertEqual(fresh.instrument, 3)
        XCTAssertEqual(fresh.inserts, [4])
        XCTAssertEqual(try? fresh.locate(.instrument).get(), 3)
        XCTAssertEqual(try? fresh.locate(.insert(1)).get(), 4)
        XCTAssertEqual(fresh.locate(.insert(2)), .failure(.noInsert(2, available: 1)))
    }

    /// An instrument track with nothing on it, as read in Logic 13: the instrument slot is the button "Instrument".
    func testEmptyInstrumentSlotIsNotTheInsertBelowIt() {
        let empty = PluginSlots.Layout([E(kind: .emptyInsert, y: 930), E(kind: .slot(plugin: nil), y: 902), E(kind: .midiSlot, y: 874)])
        XCTAssertEqual(empty.instrument, 1)
        XCTAssertEqual(empty.inserts, [0])
        XCTAssertNil(empty.plugin(at: 1))
        // Should the instrument slot ever go unrecognised, say so rather than use the insert.
        let unrecognised = PluginSlots.Layout([E(kind: .emptyInsert, y: 930), E(kind: .other, y: 902), E(kind: .midiSlot, y: 874)])
        XCTAssertEqual(unrecognised.locate(.instrument), .failure(.noInstrumentSlot))
        XCTAssertEqual(unrecognised.inserts, [0])
    }

    func testInsertNumbersCountEmptiedSlots() {
        XCTAssertEqual(withGap.instrument, 4)
        XCTAssertEqual(withGap.inserts, [3, 2, 0])
        XCTAssertNil(withGap.plugin(at: withGap.inserts[0]))
        XCTAssertEqual(withGap.plugin(at: withGap.inserts[1]), "Pro-Q 4")
        XCTAssertEqual(withGap.plugins["insert slot 2"], .some("Pro-Q 4"))
    }

    func testChangesListEverySlotThatDiffers() {
        XCTAssertEqual(fresh.changes(to: fresh), [])
        let after = PluginSlots.Layout([
            E(kind: .midiSlot, y: 874), E(kind: .slot(plugin: "Serum 2"), y: 902),
            E(kind: .slot(plugin: "Pro-Q 4"), y: 930), E(kind: .slot(plugin: nil), y: 952),
        ])
        XCTAssertEqual(fresh.changes(to: after), [
            "instrument slot: 'Serum 2' (was 'Splice Bri')",
            "insert slot 1: 'Pro-Q 4' (was empty)",
        ])
    }

    func testAudioStripsHaveInsertsOnly() {
        let audio = PluginSlots.Layout([E(kind: .slot(plugin: nil), y: 960), E(kind: .slot(plugin: "Channel EQ"), y: 900), E(kind: .other, y: 1000)])
        XCTAssertNil(audio.instrument)
        XCTAssertEqual(audio.inserts, [1, 0], "top first")
        XCTAssertEqual(audio.locate(.instrument), .failure(.noInstrumentSlot))
    }

    func testTargets() {
        XCTAssertEqual(PluginSlots.Target("instrument"), .instrument)
        XCTAssertEqual(PluginSlots.Target("Instrument"), .instrument)
        XCTAssertEqual(PluginSlots.Target("3"), .insert(3))
        XCTAssertNil(PluginSlots.Target("0"))
        XCTAssertNil(PluginSlots.Target("16"))
        XCTAssertNil(PluginSlots.Target("eq"))
        XCTAssertEqual(PluginSlots.Target.insert(2).label, "insert slot 2")
    }

    func testShortenedNames() {
        XCTAssertTrue(PluginSlots.shows("Serum 2", plugin: "Serum 2"))
        XCTAssertTrue(PluginSlots.shows("Splice Bri", plugin: "Splice Bridge"))
        XCTAssertTrue(PluginSlots.shows("VPS Avenge", plugin: "VPS Avenger 2"))
        XCTAssertFalse(PluginSlots.shows("Serum 2 FX", plugin: "Serum 2"), "a longer name is another plug-in")
        XCTAssertFalse(PluginSlots.shows("Serum", plugin: "Serum 2"), "Serum (1) is not Serum 2")
        XCTAssertFalse(PluginSlots.shows("Pro-Q 2", plugin: "Pro-Q 4"))
        XCTAssertFalse(PluginSlots.shows(nil, plugin: "Serum 2"))
        XCTAssertFalse(PluginSlots.shows("Splice Bri", plugin: "Serum 2"))
    }

    /// Menu frames measured in Logic 13.
    func testMenuPositions() {
        XCTAssertEqual(PluginSlots.resultRows(menuHeight: 65), 1)
        XCTAssertEqual(PluginSlots.resultRows(menuHeight: 87), 2)
        XCTAssertEqual(PluginSlots.resultRows(menuHeight: 43), 0)
        XCTAssertEqual(PluginSlots.firstResult(menu: CGRect(x: 164, y: 935, width: 256, height: 65))?.y, 983)
        XCTAssertEqual(PluginSlots.firstResult(menu: CGRect(x: 213, y: 896, width: 238, height: 87))?.y, 944)
        XCTAssertNil(PluginSlots.firstResult(menu: CGRect(x: 0, y: 0, width: 230, height: 40)))
        XCTAssertEqual(PluginSlots.noPlugin(menu: CGRect(x: 213, y: 819, width: 230, height: 615)).y, 901)
    }

    /// The Stereo / Dual Mono menu that opens beside a search result.
    func testFormatMenu() {
        let menu = CGRect(x: 600, y: 900, width: 256, height: 285)
        let right = CGRect(x: 850, y: 940, width: 120, height: 54), left = CGRect(x: 486, y: 940, width: 120, height: 54)
        XCTAssertNil(PluginSlots.submenu(of: menu, among: [menu]))
        XCTAssertEqual(PluginSlots.submenu(of: menu, among: [menu, right]), right)
        XCTAssertEqual(PluginSlots.submenu(of: menu, among: [left, menu]), left)
        XCTAssertEqual(PluginSlots.firstFormat(submenu: right), CGPoint(x: 910, y: 956))
    }
}
