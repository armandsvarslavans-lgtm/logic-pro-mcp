import XCTest
@testable import LogicProMCP

final class SampleTagsTests: XCTestCase {
    let packs = "/Users/x/Splice/sounds/packs/"

    func tags(_ rest: String) -> SampleTags { SampleTags.parse(path: packs + rest) }
    func key(_ pc: Int, _ mode: MusicalKey.Mode?) -> MusicalKey { MusicalKey(pitchClass: pc, mode: mode) }

    func testSpliceStyleLoopNames() {
        let vox = tags("Hybrid Beats/VoxLoops/SS_FT_D#_130bpm_EduardaVox2_VoxLoops.wav")
        XCTAssertEqual(vox.bpm, 130)
        XCTAssertEqual(vox.key, key(3, nil))
        XCTAssertEqual(vox.kind, .loop)

        let hook = tags("West African Voices/Loops/Female/Hooks/SS_AV_120_hook_kassaro_Gbmin.wav")
        XCTAssertEqual(hook.bpm, 120)
        XCTAssertEqual(hook.key, key(6, .minor))
        XCTAssertEqual(hook.instrument, "vocal")

        let bass = tags("RAGE WAVE/loops/bass_loops/ORBIT_150_bass_808_loop_jump_D#m.wav")
        XCTAssertEqual(bass.bpm, 150)
        XCTAssertEqual(bass.key, key(3, .minor))
        XCTAssertEqual(bass.instrument, "bass")

        let choir = tags("NIGHTISM/Music_Loops/Bpm85_Am_Electronic_Soul_Choir_Loop.wav")
        XCTAssertEqual(choir.bpm, 85)
        XCTAssertEqual(choir.key, key(9, .minor))

        let guitar = tags("Aukoustics/Loops/Plucks__Mallets/SO_AU_90_guitar_bottle_pop_Bbmin.wav")
        XCTAssertEqual(guitar.key, key(10, .minor))
        XCTAssertEqual(guitar.instrument, "guitar")
    }

    func testOneShotsAndTakeNumbers() {
        let bass = tags("Chill LoFi/oneshots/One_Shots_Bass/CLFHH_one_shot_bass_electric_extra_15_C.wav")
        XCTAssertEqual(bass.kind, .oneShot)
        XCTAssertNil(bass.bpm, "15 is a take number, not a tempo")
        XCTAssertEqual(bass.key, key(0, nil))
        XCTAssertEqual(bass.instrument, "bass")

        let kick = tags("Echelon/one_shots/drums/kick/ZEN_EMH_kick_uno.wav")
        XCTAssertEqual(kick.kind, .oneShot)
        XCTAssertEqual(kick.instrument, "kick")
        XCTAssertNil(kick.key)

        let gong = tags("Sounds of KSHMR Vol. 2/KSHMR_Chinese_Gong_02.wav")
        XCTAssertNil(gong.bpm)
        XCTAssertEqual(gong.kind, .unknown)
    }

    func testTempoFromFolderOnlyWhenItSaysBPM() {
        let prc = tags("Disco House Drums/Disco_House_Drums_125bpm/sm101_dhd125_tribal_prc.wav")
        XCTAssertEqual(prc.bpm, 125)
        XCTAssertEqual(prc.kind, .loop)
        XCTAssertEqual(prc.instrument, "percussion")
        XCTAssertEqual(tags("Afterhours/Top_Loops/PMAFT_Top_Loop_18_124BPM.wav").bpm, 124)
        XCTAssertEqual(tags("Tech Funk/Percussion_Loops/TFH_Shaker_02_124.wav").bpm, 124)
        XCTAssertNil(tags("Pack/Kit_120/Snare_Hit.wav").bpm, "a bare number in a folder is not a tempo")
    }

    func testWordsThatAreNotKeys() {
        XCTAssertNil(tags("Luminous/Beta_120_Ab11_StringTexture01.wav").key, "Ab11 is a chord, Beta a word")
        XCTAssertNil(tags("Pack/Loops/X_120_Bass_Echo_Fade.wav").key)
        XCTAssertEqual(tags("Pack/Side B/loops/Y_90_keys_Ebmin.wav").key, key(3, .minor))
        XCTAssertEqual(tags("Pack/loops/Z_100_lead_F_sharp_minor.wav").key, key(6, .minor))
        XCTAssertNil(tags("Pack/loops/E_100_hat_loop.wav").key, "a pack code at the start is not a key")
    }

    func testKeyParsingForQueries() {
        XCTAssertEqual(MusicalKey.parse("C"), key(0, nil))
        XCTAssertEqual(MusicalKey.parse("Am"), key(9, .minor))
        XCTAssertEqual(MusicalKey.parse("F# minor"), key(6, .minor))
        XCTAssertEqual(MusicalKey.parse("Eb major"), key(3, .major))
        XCTAssertEqual(MusicalKey.parse("Dbmin"), key(1, .minor))
        XCTAssertNil(MusicalKey.parse("H"))
        XCTAssertEqual(key(1, .minor).name, "C# minor")
        XCTAssertEqual(key(10, .major).name, "Bb major")
    }

    func entry(_ rest: String, seconds: Double? = nil) -> SampleEntry {
        let path = packs + rest
        return SampleEntry(path: path, pack: SampleEntry.pack(of: path), tags: SampleTags.parse(path: path), seconds: seconds)
    }

    func testTempoMatchingWithHalfAndDoubleTime() {
        var q = SampleQuery()
        q.bpm = 150
        XCTAssertEqual(q.tempoRatio(of: 150), 1)
        XCTAssertEqual(q.tempoRatio(of: 148), 1)
        XCTAssertEqual(q.tempoRatio(of: 75), 2)
        XCTAssertNil(q.tempoRatio(of: 140))
        q.halfDouble = false
        XCTAssertNil(q.tempoRatio(of: 75))

        q = SampleQuery()
        q.bpm = 150
        XCTAssertTrue(q.matches(entry("P/loops/A_150_hat_loop.wav")))
        XCTAssertFalse(q.matches(entry("P/loops/A_120_hat_loop.wav")))
        XCTAssertFalse(q.matches(entry("P/loops/hat_loop_noTempo.wav")), "a loop with no tempo cannot be matched")
        XCTAssertTrue(q.matches(entry("P/one_shots/kick/K_120_kick.wav")), "one-shots ignore tempo")
    }

    func testKeyMatching() {
        var q = SampleQuery()
        q.key = key(0, .major)
        XCTAssertTrue(q.matches(entry("P/loops/A_120_keys_Cmaj.wav")))
        XCTAssertTrue(q.matches(entry("P/loops/A_120_keys_Am.wav")), "A minor shares C major's notes")
        XCTAssertFalse(q.matches(entry("P/loops/A_120_keys_Cmin.wav")))
        XCTAssertTrue(q.matches(entry("P/loops/A_120_keys_A.wav")), "a bare A may be A minor")
        XCTAssertFalse(q.matches(entry("P/loops/A_120_keys_E.wav")))
        XCTAssertTrue(q.matches(entry("P/loops/A_120_hat_loop.wav")), "drums suit any key")
        XCTAssertFalse(q.matches(entry("P/loops/A_120_synth_loop.wav")), "a pitched sound with no key is left out")
        q.includeUnkeyed = true
        XCTAssertTrue(q.matches(entry("P/loops/A_120_synth_loop.wav")))
        q.keyMatch = .exact
        XCTAssertFalse(q.matches(entry("P/loops/A_120_keys_Am.wav")))
    }

    func testRankingPrefersExactTempoAndWholeBars() {
        var q = SampleQuery()
        q.bpm = 150
        let samples = [
            entry("P/loops/A_75_drum_loop.wav", seconds: 12.8),   // 4 bars at 75
            entry("P/loops/B_150_drum_loop.wav", seconds: 5.0),    // 3.125 bars
            entry("P/loops/C_150_drum_loop.wav", seconds: 6.4),    // 4 bars
        ]
        XCTAssertEqual(q.search(samples, limit: 3).map(\.name), ["C_150_drum_loop.wav", "B_150_drum_loop.wav", "A_75_drum_loop.wav"])
        XCTAssertEqual(samples[2].bars, 4)
        XCTAssertEqual(samples[0].pack, "P")
    }
}

final class ArrangeSnapshotTests: XCTestCase {
    typealias Snap = ArrangeSnapshot

    func testLaneDescriptions() {
        XCTAssertEqual(Snap.lane(fromDescription: "Track 2 “TS_IR_150_hats”")?.index, 1)
        XCTAssertEqual(Snap.lane(fromDescription: "Track 12 “Kick In”")?.name, "Kick In")
        XCTAssertNil(Snap.lane(fromDescription: "Tracks time ruler"))
        XCTAssertNil(Snap.lane(fromDescription: ""))
    }

    func testFindsTheNewRegion() {
        let hats = Snap.Region(name: "hats.1", x: -221, width: 384)
        let before = Snap(tempo: 150, playheadX: 163, lanes: [
            .init(index: 0, name: "Audio 1", regions: []),
            .init(index: 1, name: "hats", regions: [hats]),
        ])
        var after = before
        after.lanes.append(.init(index: 2, name: "hats", regions: [.init(name: "hats.2", x: 163, width: 384)]))
        let hit = after.newRegion(since: before)
        XCTAssertEqual(hit?.lane.index, 2)
        XCTAssertEqual(hit?.region.name, "hats.2")
        XCTAssertNil(before.newRegion(since: before))

        // A copy pasted on the same track with the same name is still new.
        var copied = after
        copied.lanes[2].regions.append(.init(name: "hats.2", x: 547, width: 384))
        XCTAssertEqual(copied.newRegion(since: after)?.region.x, 547)
        XCTAssertEqual(copied.lane(named: "hats", near: 2)?.index, 2)
    }

    func testBarScaleFromLogicsRuler() throws {
        // Logic 13 at default zoom: region at bar 1 starts at -221, playhead at bar 2 is 48 points on.
        let scale = try XCTUnwrap(BarScale(regionX: -221, regionBar: 1, playheadX: -173, playheadBar: 2))
        XCTAssertEqual(scale.pointsPerBar, 48)
        XCTAssertEqual(scale.bar(at: 163), 9)
        XCTAssertEqual(scale.bars(width: 384), 8)
        XCTAssertEqual(BarScale.tidy(8.03), 8)
        XCTAssertEqual(BarScale.tidy(4.5), 4.5)
        XCTAssertNil(BarScale(regionX: 0, regionBar: 1, playheadX: 0, playheadBar: 2), "no width between the two points")
    }
}
